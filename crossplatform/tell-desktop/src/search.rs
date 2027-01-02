//! `Strg+K`: eine Trefferliste über Verlauf, Meetings und Wörter (Parität zu Tell macOS `CommandSearchIndex`).
//!
//! Kein Chat, keine generierten Antworten: Jeder Treffer ist ein wörtlicher Ausschnitt aus Diktat, Meeting oder
//! Wörterbuch mit Bereich des ersten Suchworts (fett) und Sprungziel. Gruppen in fester Reihenfolge `history`,
//! `meetings`, `words`, je höchstens 5 Treffer; Meetings höchstens 2 Treffer je Meeting. Suche ohne Groß-/Kleinschreibung
//! und Akzente, mehrere Wörter müssen alle vorkommen. Alles lokal; der Mensch sieht hier auch lokale (POINT/Kunde)
//! Meetings, Agents nie (dafür gilt `mcp.rs`).
//!
//! Verlauf: `<home>/data/recordings/<id>.txt` (eingefügter Text), optional `<id>.raw.txt` (Rohtext) und
//! `<id>.meta.json` (`{"app": "Word", "exe": "C:\\…\\WINWORD.EXE"}`, Ziel-App für Icon und Ort). Neueste zuerst.

use crate::clips::ClipStore;
use crate::meetings::MeetingStore;
use serde::Serialize;
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
    time::{Instant, SystemTime, UNIX_EPOCH},
};
use tell_core::fingerprint::{DirStamp, FileStamp};
use tell_core::{glossary::GlossaryStore, home::Paths, snippets::SnippetStore};

pub const PER_GROUP: usize = 5;
pub const PER_MEETING: usize = 2;

/// Eine Zeile des Diktatverlaufs
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct HistoryRow {
    pub id: String,
    pub text: String,
    pub raw_text: String,
    /// Sekunden seit 1970 (Änderungszeit der Textdatei)
    pub timestamp: Option<f64>,
    /// Anzeigename der Ziel-App, falls bekannt
    pub app: Option<String>,
    /// EXE der Ziel-App (Schlüssel für `app_icons`), falls bekannt
    pub exe: Option<String>,
}

fn valid_history_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Zugestellte Diktate mit Text, neueste zuerst
pub fn history_rows(home: &Path) -> Vec<HistoryRow> {
    // MCP prüft geschützte Begriffe auch im Rohtext.
    read_history(home, true)
}

fn read_history(home: &Path, include_raw: bool) -> Vec<HistoryRow> {
    let dir = Paths::new(home).recordings();
    let Ok(entries) = fs::read_dir(&dir) else {
        return vec![];
    };
    let mut rows = vec![];
    for e in entries.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        let Some(id) = name.strip_suffix(".txt").filter(|id| !id.ends_with(".raw") && valid_history_id(id)) else {
            continue;
        };
        let Ok(text) = fs::read_to_string(e.path()) else { continue };
        let text = text.trim().to_string();
        if text.is_empty() {
            continue;
        }
        let timestamp = e
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64());
        let raw_text = if include_raw {
            fs::read_to_string(dir.join(format!("{id}.raw.txt"))).map(|s| s.trim().to_string()).unwrap_or_default()
        } else {
            String::new()
        };
        let meta: serde_json::Value = fs::read(dir.join(format!("{id}.meta.json")))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        let field = |k: &str| meta.get(k).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        rows.push(HistoryRow {
            id: id.to_string(),
            text,
            raw_text,
            timestamp,
            app: field("app"),
            exe: field("exe"),
        });
    }
    rows.sort_by(|a, b| {
        b.timestamp
            .unwrap_or(0.)
            .total_cmp(&a.timestamp.unwrap_or(0.))
            .then_with(|| b.id.cmp(&a.id))
    });
    rows
}

// MARK: Falten mit Rückabbildung

/// Klein und ohne Akzente („Café“ → „cafe“). `ß` bleibt.
pub fn fold(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        fold_char(c, |d| out.push(d));
    }
    out
}

fn fold_char(c: char, mut push: impl FnMut(char)) {
    if c.is_ascii() {
        push(c.to_ascii_lowercase());
        return;
    }
    for l in c.to_lowercase() {
        unicode_normalization::char::decompose_canonical(l, |d| {
            if !unicode_normalization::char::is_combining_mark(d) {
                push(d)
            }
        });
    }
}

/// Byte-Bereich von `term` (schon gefaltet) im Originaltext
pub fn find_folded(text: &str, term: &str) -> Option<(usize, usize)> {
    if term.is_empty() {
        return None;
    }
    let mut folded = String::with_capacity(text.len());
    // je Byte des gefalteten Texts: Byte-Bereich des Quellzeichens
    let mut src: Vec<(usize, usize)> = Vec::with_capacity(text.len());
    for (i, c) in text.char_indices() {
        let end = i + c.len_utf8();
        fold_char(c, |d| {
            folded.push(d);
            src.extend(std::iter::repeat_n((i, end), d.len_utf8()));
        });
    }
    let at = folded.find(term)?;
    Some((src[at].0, src[at + term.len() - 1].1))
}

pub fn terms(query: &str) -> Vec<String> {
    fold(query)
        .split(|c: char| c.is_whitespace() || c == ',')
        .filter(|t| !t.is_empty())
        .map(str::to_string)
        .collect()
}

/// Einzeiliger Ausschnitt mit dem Suchwort früh im Blick; Wortgrenzen bleiben ganz, Kürzungen mit „…“.
/// Gibt Text und Byte-Bereich des Suchworts darin zurück.
pub fn excerpt(text: &str, term: &str, lead: usize, length: usize) -> (String, Option<(usize, usize)>) {
    let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let chars: Vec<(usize, char)> = line.char_indices().collect();
    let Some((mb, me)) = find_folded(&line, term) else {
        if chars.len() > length {
            let cut = chars[length].0;
            return (format!("{} …", &line[..cut]), None);
        }
        return (line, None);
    };
    let m_lo = chars.iter().position(|(b, _)| *b == mb).unwrap_or(0);
    let m_hi = chars.iter().position(|(b, _)| *b >= me).unwrap_or(chars.len());
    let mut lo = m_lo.saturating_sub(lead);
    while lo > 0 && !chars[lo - 1].1.is_whitespace() {
        lo -= 1;
    }
    let mut hi = chars.len().min(m_hi.max(lo + length));
    while hi < chars.len() && !chars[hi].1.is_whitespace() {
        hi += 1;
    }
    let byte = |ci: usize| chars.get(ci).map_or(line.len(), |(b, _)| *b);
    let prefix = if lo > 0 { "… " } else { "" };
    let suffix = if hi < chars.len() { " …" } else { "" };
    let (b_lo, b_hi) = (byte(lo), byte(hi));
    let out = format!("{prefix}{}{suffix}", &line[b_lo..b_hi]);
    let start = prefix.len() + mb - b_lo;
    (out, Some((start, start + (me - mb))))
}

// MARK: Treffer

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum SearchGroup {
    History,
    Meetings,
    Clips,
    Words,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct SearchHit {
    /// Stabil je Quelle: `h<id>`, `m<meeting>:<feld>:<index>`, `g<begriff>`, `s<id>`
    pub id: String,
    pub group: SearchGroup,
    /// wörtlicher Ausschnitt
    pub text: String,
    /// Byte-Bereich des ersten Suchworts in `text` (Rust/Server)
    pub match_range: Option<(usize, usize)>,
    /// Derselbe Bereich in UTF-16-Einheiten (für `String.slice` in der Oberfläche)
    pub match_utf16: Option<(usize, usize)>,
    /// App, Meeting-Titel oder Bereich
    pub place: Option<String>,
    /// Sekunden seit 1970
    pub timestamp: Option<f64>,
    /// Sprungziel in der Oberfläche: `history`, `meetings`, `glossary`, `snippets`
    pub route: String,
    pub target_id: String,
    /// Meeting-Sekunde (nur Meetings)
    pub t_sec: Option<f64>,
    /// EXE der Ziel-App für das Icon (nur Verlauf)
    pub app_exe: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct SearchResults {
    pub query: String,
    pub history: Vec<SearchHit>,
    pub meetings: Vec<SearchHit>,
    pub clips: Vec<SearchHit>,
    pub words: Vec<SearchHit>,
    pub took_ms: f64,
}

impl SearchResults {
    pub fn is_empty(&self) -> bool {
        self.history.is_empty() && self.meetings.is_empty() && self.clips.is_empty() && self.words.is_empty()
    }
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::to_value(self).unwrap_or_default()
    }
}

fn utf16_range(text: &str, r: Option<(usize, usize)>) -> Option<(usize, usize)> {
    let (a, b) = r?;
    let lo = text.get(..a)?.encode_utf16().count();
    Some((lo, lo + text.get(a..b)?.encode_utf16().count()))
}

struct Doc {
    group: SearchGroup,
    id: String,
    text: String,
    folded: String,
    place: Option<String>,
    timestamp: Option<f64>,
    route: &'static str,
    target_id: String,
    app_exe: Option<String>,
    /// Snippet: Text (Vorschau) für Treffer nur im Text
    snippet_text: Option<String>,
}

struct MeetingDoc {
    meeting_id: String,
    title: String,
    started: f64,
    /// (Feld, Index, Sekunde, Text, gefaltet)
    fields: Vec<(&'static str, usize, Option<f64>, String, String)>,
}

/// Durchsuchbarer Stand, einmal gebaut (z. B. beim Öffnen von Strg+K); `search` ist rein und schnell.
pub struct SearchIndex {
    docs: Vec<Doc>,
    meetings: Vec<MeetingDoc>,
}

fn snippet_preview(text: &str) -> String {
    let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.chars().count() > 80 {
        line.chars().take(80).collect::<String>() + " …"
    } else {
        line
    }
}

impl SearchIndex {
    /// Verlauf, Meetings (lokal, inklusive POINT/Kunde: nur der Mensch sieht das), Videos, Wörterbuch und Textbausteine
    pub fn load(home: &Path) -> Self {
        let paths = Paths::new(home);
        let meetings = MeetingStore::new(home).list().unwrap_or_default();
        let clips = ClipStore::new(home).list().unwrap_or_default();
        let glossary = GlossaryStore::new(paths.glossary()).load();
        let snippets = SnippetStore::at_home(home).active();
        let history = read_history(home, false);
        let mut docs = Vec::with_capacity(history.len() + clips.len() + glossary.terms.len() + snippets.len());
        for h in history {
            docs.push(Doc {
                group: SearchGroup::History,
                id: format!("h{}", h.id),
                folded: fold(&h.text),
                text: h.text,
                place: h.app,
                timestamp: h.timestamp,
                route: "history",
                target_id: h.id,
                app_exe: h.exe,
                snippet_text: None,
            });
        }
        for c in clips {
            let title = c.display_title();
            docs.push(Doc {
                group: SearchGroup::Clips,
                id: format!("c{}", c.id),
                folded: fold(&format!("{title} {} {} {} {}", c.title, c.note, c.window_title, c.transcript)),
                text: title.to_string(),
                place: Some(if c.kind == crate::clips::ClipKind::Video { "Video".into() } else { "Foto".into() }),
                timestamp: Some(c.created).filter(|t| *t > 0.),
                route: "clips",
                target_id: c.id,
                app_exe: None,
                snippet_text: None,
            });
        }
        let mut aliases: HashMap<&str, Vec<&str>> = HashMap::new();
        for (heard, term) in &glossary.aliases {
            aliases.entry(term).or_default().push(heard);
        }
        for term in &glossary.terms {
            let heard = aliases.get(term.as_str()).map(Vec::as_slice).unwrap_or_default();
            docs.push(Doc {
                group: SearchGroup::Words,
                id: format!("g{term}"),
                folded: fold(&format!("{term} {}", heard.join(" "))),
                text: term.clone(),
                place: Some(if heard.is_empty() { "Wörterbuch".into() } else { format!("gehört: {}", heard.join(", ")) }),
                timestamp: None,
                route: "glossary",
                target_id: term.clone(),
                app_exe: None,
                snippet_text: None,
            });
        }
        for s in snippets {
            let preview = snippet_preview(&s.text);
            docs.push(Doc {
                group: SearchGroup::Words,
                id: format!("s{}", s.id),
                folded: fold(&format!("{} {}", s.trigger, s.text)),
                text: s.trigger,
                place: Some(preview),
                timestamp: Some(s.updated).filter(|t| *t > 0.),
                route: "snippets",
                target_id: s.id,
                app_exe: None,
                snippet_text: Some(s.text),
            });
        }
        let mut meetings = meetings
            .into_iter()
            .map(|mut m| {
                let mut fields = Vec::with_capacity(1 + m.notes.len() + m.markers.len() + m.segments.len());
                let mut add = |field, i, time, text: String| {
                    let folded = fold(&text);
                    fields.push((field, i, time, text, folded));
                };
                add("title", 0, None, m.title.clone());
                for (i, n) in m.notes.into_iter().enumerate() {
                    add("note", i, Some(n.anchor_sec), n.text);
                }
                for (i, k) in m.markers.into_iter().enumerate() {
                    add("marker", i, Some(k.ts_sec), k.text);
                }
                let mut order: Vec<usize> = (0..m.segments.len()).collect();
                order.sort_by(|a, b| m.segments[*a].ts_sec.total_cmp(&m.segments[*b].ts_sec));
                for i in order {
                    let s = &mut m.segments[i];
                    add("transcript", i, Some(s.ts_sec), std::mem::take(&mut s.text));
                }
                MeetingDoc { meeting_id: m.id, title: m.title, started: m.started, fields }
            })
            .collect::<Vec<_>>();
        meetings.sort_by(|a, b| b.started.total_cmp(&a.started));
        Self { docs, meetings }
    }

    pub fn search(&self, query: &str) -> SearchResults {
        self.search_limited(query, PER_GROUP)
    }

    pub fn search_limited(&self, query: &str, per_group: usize) -> SearchResults {
        let started = Instant::now();
        let q = terms(query);
        let mut out = SearchResults {
            query: query.trim().to_string(),
            history: vec![],
            meetings: vec![],
            clips: vec![],
            words: vec![],
            took_ms: 0.,
        };
        if q.is_empty() {
            return out;
        }
        let first = &q[0];
        for d in &self.docs {
            let full = match d.group {
                SearchGroup::History => out.history.len() >= per_group,
                SearchGroup::Clips => out.clips.len() >= per_group,
                SearchGroup::Words => out.words.len() >= per_group,
                SearchGroup::Meetings => true,
            };
            if full || !q.iter().all(|t| d.folded.contains(t.as_str())) {
                continue;
            }
            let (mut text, mut range) = match d.group {
                SearchGroup::History | SearchGroup::Clips => excerpt(&d.text, first, 24, 110),
                _ => (d.text.clone(), find_folded(&d.text, first)),
            };
            let mut place = d.place.clone();
            // Baustein passt nur im Text: Textausschnitt fett zeigen, der Auslöser wandert in `place`
            if range.is_none() {
                if let Some(body) = &d.snippet_text {
                    let (t, r) = excerpt(body, first, 16, 70);
                    if r.is_some() {
                        text = t;
                        range = r;
                        place = Some(d.text.clone());
                    }
                }
            }
            let hit = SearchHit {
                id: d.id.clone(),
                group: d.group,
                match_utf16: utf16_range(&text, range),
                text,
                match_range: range,
                place,
                timestamp: d.timestamp,
                route: d.route.into(),
                target_id: d.target_id.clone(),
                t_sec: None,
                app_exe: d.app_exe.clone(),
            };
            match d.group {
                SearchGroup::History => out.history.push(hit),
                SearchGroup::Clips => out.clips.push(hit),
                SearchGroup::Words => out.words.push(hit),
                SearchGroup::Meetings => {}
            }
            if out.history.len() >= per_group && out.clips.len() >= per_group && out.words.len() >= per_group {
                break;
            }
        }
        'meetings: for m in &self.meetings {
            let mut n = 0;
            for (field, index, t, text, folded) in &m.fields {
                if out.meetings.len() >= per_group {
                    break 'meetings;
                }
                if n >= PER_MEETING {
                    break;
                }
                if !q.iter().all(|term| folded.contains(term.as_str())) {
                    continue;
                }
                n += 1;
                let (text, range) = excerpt(text, first, 24, 110);
                out.meetings.push(SearchHit {
                    id: format!("m{}:{field}:{index}", m.meeting_id),
                    group: SearchGroup::Meetings,
                    match_utf16: utf16_range(&text, range),
                    text,
                    match_range: range,
                    place: Some(if *field == "title" { "Meeting".into() } else { m.title.clone() }),
                    timestamp: Some(m.started + t.unwrap_or(0.)),
                    route: "meetings".into(),
                    target_id: m.meeting_id.clone(),
                    t_sec: *t,
                    app_exe: None,
                });
            }
        }
        out.took_ms = started.elapsed().as_secs_f64() * 1000.;
        out
    }
}

// MARK: Platten-Fingerabdruck & RAM-Cache für `search_all`

#[derive(Debug, Clone, PartialEq, Eq)]
struct DiskFingerprint {
    data_dir_modified: Option<SystemTime>,
    recordings: DirStamp,
    meetings: DirStamp,
    clips: DirStamp,
    glossary: FileStamp,
    snippets: FileStamp,
}

impl DiskFingerprint {
    fn of(home: &Path) -> Self {
        let paths = Paths::new(home);
        Self {
            data_dir_modified: fs::metadata(home.join("data")).ok().and_then(|m| m.modified().ok()),
            recordings: DirStamp::of(&paths.recordings(), |n| n.ends_with(".txt") || n.ends_with(".meta.json")),
            meetings: DirStamp::of(&home.join("data").join("meetings"), |n| n.ends_with(".json")),
            clips: DirStamp::of_nested_file(&home.join("data").join("clips"), "clip.json"),
            glossary: FileStamp::of(&paths.glossary()),
            snippets: FileStamp::of(&paths.snippets()),
        }
    }
}

struct CachedSearchIndex {
    fingerprint: DiskFingerprint,
    index: Arc<SearchIndex>,
}

const MAX_CACHED_HOMES: usize = 16;

fn search_cache() -> &'static Mutex<HashMap<PathBuf, CachedSearchIndex>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, CachedSearchIndex>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn cached_index(home: &Path) -> (Arc<SearchIndex>, bool) {
    let fingerprint = DiskFingerprint::of(home);
    {
        let cache = search_cache().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = cache.get(home) {
            if entry.fingerprint == fingerprint {
                return (Arc::clone(&entry.index), true);
            }
        }
    }
    let index = Arc::new(SearchIndex::load(home));
    let mut cache = search_cache().lock().unwrap_or_else(|e| e.into_inner());
    if cache.len() >= MAX_CACHED_HOMES && !cache.contains_key(home) {
        cache.clear();
    }
    cache.insert(home.to_path_buf(), CachedSearchIndex { fingerprint, index: Arc::clone(&index) });
    (index, false)
}

/// Über den RAM-Cache suchen (für `GET /api/search?q=…`): lädt nur neu, wenn sich auf Platte Verlauf, Meetings,
/// Wörterbuch oder Textbausteine geändert haben.
pub fn search_all(home: &Path, query: &str) -> SearchResults {
    let started = Instant::now();
    if terms(query).is_empty() {
        return SearchIndex { docs: vec![], meetings: vec![] }.search(query);
    }
    let (index, _) = cached_index(home);
    let mut r = index.search(query);
    r.took_ms = started.elapsed().as_secs_f64() * 1000.;
    r
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folding_maps_back_to_original_bytes() {
        assert_eq!(fold("Café ÄÖÜ Straße"), "cafe aou straße");
        let text = "Grüße an René";
        let (a, b) = find_folded(text, "rene").unwrap();
        assert_eq!(&text[a..b], "René");
        let (a, b) = find_folded(text, "gruße").unwrap();
        assert_eq!(&text[a..b], "Grüße");
        assert_eq!(find_folded(text, "xyz"), None);
        assert_eq!(terms(" Budget,  YOGA "), vec!["budget", "yoga"]);
    }

    #[test]
    fn excerpt_keeps_words_and_marks_match() {
        let long = format!("{} Entscheidung über das Büdget {}", "wort ".repeat(30), "ende ".repeat(40));
        let (t, r) = excerpt(&long, "budget", 24, 110);
        let (a, b) = r.unwrap();
        assert_eq!(&t[a..b], "Büdget");
        assert!(t.starts_with("… ") && t.ends_with(" …"));
        let (t, r) = excerpt("kurz", "x", 24, 110);
        assert_eq!((t.as_str(), r), ("kurz", None));
        assert_eq!(utf16_range("Ä😀b", Some((6, 7))), Some((3, 4)));
    }

    #[test]
    fn glossary_hits_keep_all_aliases_in_their_original_order() {
        let dir = tempfile::tempdir().unwrap();
        let glossary = GlossaryStore::new(Paths::new(dir.path()).glossary());
        glossary.add_term("Beispiel");
        glossary.add_term("Zweites");
        glossary.set_alias("zebra", "Beispiel");
        glossary.set_alias("alpha", "Beispiel");
        glossary.set_alias("delta", "Zweites");
        let index = SearchIndex::load(dir.path());
        let hits = index.search("alpha zebra").words;
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].text, "Beispiel");
        assert_eq!(hits[0].place.as_deref(), Some("gehört: alpha, zebra"));
        assert!(index.search("alpha delta").is_empty());
    }

    #[test]
    fn raw_history_is_available_for_filtering_but_not_indexed() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let recordings = Paths::new(home).recordings();
        fs::create_dir_all(&recordings).unwrap();
        fs::write(recordings.join("rec-001.txt"), "Korrigiert").unwrap();
        fs::write(recordings.join("rec-001.raw.txt"), "Rohfassung").unwrap();
        assert_eq!(history_rows(home)[0].raw_text, "Rohfassung");
        assert!(read_history(home, false)[0].raw_text.is_empty());
        let index = SearchIndex::load(home);
        assert!(index.search("Rohfassung").is_empty());
        assert_eq!(index.search("Korrigiert").history[0].target_id, "rec-001");
    }

    #[test]
    fn search_cache_hits_when_unchanged_and_invalidates_on_new_files() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        let rec_dir = Paths::new(home).recordings();
        fs::create_dir_all(&rec_dir).unwrap();
        fs::write(rec_dir.join("rec-001.txt"), "Erstes Diktat über Quartalsbudget").unwrap();

        // Erster Aufruf lädt von Platte (Miss)
        let (idx1, hit1) = cached_index(home);
        assert!(!hit1, "erster Zugriff muss von Platte laden");
        assert_eq!(search_all(home, "Quartalsbudget").history.len(), 1);

        // Zweiter Aufruf ohne Dateiänderung trifft denselben Index im RAM (Hit)
        let (idx2, hit2) = cached_index(home);
        assert!(hit2, "zweiter Zugriff ohne Plattenänderung muss Cache-Treffer sein");
        assert!(Arc::ptr_eq(&idx1, &idx2), "derselbe Index im RAM wiederverwendet");
        assert_eq!(search_all(home, "Diktat").history.len(), 1);

        // Neue Verlaufsdatei invalidiert den Cache sofort
        fs::write(rec_dir.join("rec-002.txt"), "Zweites Diktat über Meilenstein").unwrap();
        let (idx3, hit3) = cached_index(home);
        assert!(!hit3, "neue Datei muss Cache invalidieren");
        assert!(!Arc::ptr_eq(&idx2, &idx3));
        let res = search_all(home, "Meilenstein");
        assert_eq!(res.history.len(), 1);
        assert_eq!(res.history[0].target_id, "rec-002");

        // Wörterbuch-Änderung invalidiert den Cache ebenfalls
        let glossary = GlossaryStore::new(Paths::new(home).glossary());
        assert!(glossary.add_term("SuperWispr"));
        let (_, hit4) = cached_index(home);
        assert!(!hit4, "geändertes Wörterbuch muss Cache invalidieren");
        let res = search_all(home, "SuperWispr");
        assert_eq!(res.words.len(), 1);

        // Danach wieder Cache-Treffer
        let (_, hit5) = cached_index(home);
        assert!(hit5);
    }
}
