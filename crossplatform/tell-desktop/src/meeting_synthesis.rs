//! Belegte Meeting-Notizen ohne Netz (Parität zu Tell macOS `NoteAnchoring` + `HybridSynthesizer` mit `ExtractiveEnricher`).
//!
//! Eingabe: getippte Notizzeilen (`NoteLine`, Wortlaut heilig, Zeitanker beim ersten Zeichen fest) und das Transkript
//! (`MeetingSegment`). Ausgabe: `MeetingSynthesis` mit
//! - je Notiz den Ergänzungen (`Ergänzt`, `Beschluss`) aus dem Transkript nahe am Anker,
//! - To-dos aus eigenen `todo`-Zeilen oder Zusagen im Transkript,
//! - nicht notierten Themen (`Nicht notiert`),
//! - der Zahl verworfener, unbelegter Aussagen.
//!
//! Beleg-Regel (wie Mac): Jede Ergänzung, jeder Beschluss, jedes To-do aus dem Transkript und jeder nicht notierte Punkt
//! zeigt auf ein echtes Segment (`segment_index`, `ts_sec`, `speaker`) mit wörtlichem Zitat. Was das nicht erfüllt (auch
//! Vorschläge eines lokalen Modells, siehe `enforce_evidence`), fällt heraus und zählt in `omitted_unverified_count`.
//! Alles ist deterministisch und läuft offline, also auch für lokale Profile (POINT, Kunde).

use crate::meetings::{auto_title, is_room, speaker_name, Meeting, MeetingSegment, Speaker};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};

/// Eine getippte Notizzeile. `anchor_sec` = Meeting-Sekunde des ersten Zeichens; spätere Bearbeitungen verschieben ihn nie.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NoteLine {
    pub id: String,
    pub text: String,
    pub anchor_sec: f64,
}

/// Wörtlicher Beleg: Index in `Meeting::segments`, Start des Segments, Sprecher-Label, Zitat (Teil des Segmenttexts).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EvidenceRef {
    pub segment_index: usize,
    pub ts_sec: f64,
    pub speaker: String,
    pub quote: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum EvidenceKind {
    /// `Ergänzt`
    Detail,
    /// `Beschluss`
    Decision,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EvidenceItem {
    pub kind: EvidenceKind,
    pub text: String,
    #[serde(default)]
    pub evidence: Vec<EvidenceRef>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EnrichedNote {
    #[serde(default)]
    pub note_id: String,
    /// Wortlaut der Notiz, unverändert
    pub note_text: String,
    pub anchor_sec: f64,
    #[serde(default)]
    pub additions: Vec<EvidenceItem>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TodoItem {
    pub text: String,
    #[serde(default)]
    pub owner: Option<String>,
    /// `None` nur für eigene `todo`-Zeilen (Quelle ist dann die Notiz selbst)
    #[serde(default)]
    pub evidence: Option<EvidenceRef>,
    #[serde(default)]
    pub done: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MissedPoint {
    pub heading: String,
    pub excerpt: String,
    pub evidence: EvidenceRef,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeetingSynthesis {
    /// `local` (deterministisch) oder `local-llm` (lokales Modell, danach `enforce_evidence`)
    pub source: String,
    #[serde(default)]
    pub title_suggestion: String,
    #[serde(default)]
    pub enriched_notes: Vec<EnrichedNote>,
    #[serde(default)]
    pub todos: Vec<TodoItem>,
    #[serde(default)]
    pub missed_points: Vec<MissedPoint>,
    #[serde(default)]
    pub omitted_unverified_count: usize,
}

pub const SOURCE_LOCAL: &str = "local";
pub const SOURCE_LOCAL_LLM: &str = "local-llm";

/// Suchfenster um den Anker (Mac `NoteAnchoring.Window`): 120 s davor, 20 s danach
pub const WINDOW_BEFORE_SEC: f64 = 120.;
pub const WINDOW_AFTER_SEC: f64 = 20.;
const MAX_EVIDENCE_SEGMENTS: usize = 3;
const MAX_ADDITIONS: usize = 3;
const GAP_JOIN_SEC: f64 = 90.;
const GAP_MIN_WORDS: usize = 6;


// MARK: Notizzeilen

/// Zeile anlegen oder ändern. Neu (unbekannte oder fehlende ID, nicht leer): Anker = `now_sec`. Bestehend: nur der Text
/// ändert sich, der Anker bleibt. Leerer Text löscht die Zeile. Gibt die Zeile nach der Änderung zurück.
pub fn upsert_note(
    notes: &mut Vec<NoteLine>,
    id: Option<&str>,
    text: &str,
    now_sec: f64,
) -> Option<NoteLine> {
    let existing = id.and_then(|id| notes.iter().position(|n| n.id == id));
    match existing {
        Some(i) if text.trim().is_empty() => {
            notes.remove(i);
            None
        }
        Some(i) => {
            notes[i].text = text.to_string();
            Some(notes[i].clone())
        }
        None if text.trim().is_empty() => None,
        None => {
            let anchor = if now_sec.is_finite() { now_sec.max(0.) } else { 0. };
            let id = id
                .filter(|id| crate::meetings::valid_id(id))
                .map(str::to_string)
                .unwrap_or_else(tell_core::fsutil::uuid_v4);
            let line = NoteLine {
                id,
                text: text.to_string(),
                anchor_sec: anchor,
            };
            notes.push(line.clone());
            Some(line)
        }
    }
}

// MARK: Textwerkzeuge (Mac `TextTools`)

const STOPWORDS: &[&str] = &[
    "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "und", "oder", "aber", "wir",
    "ich", "du", "er", "sie", "es", "ihr", "uns", "euch", "mir", "mich", "dir", "dich", "ist", "sind", "war", "waren",
    "hat", "haben", "habe", "hast", "wird", "werden", "wurde", "auf", "aus", "bei", "mit", "nach", "von", "vor", "zu",
    "zum", "zur", "für", "fuer", "im", "in", "an", "am", "als", "auch", "noch", "so", "dann", "dass", "da", "ja", "nein",
    "mal", "halt", "also", "jetzt", "schon", "nur", "sehr", "ganz", "wie", "was", "wer", "wo", "the", "a", "an", "and",
    "or", "to", "of", "is", "are", "we", "i", "you", "it", "that", "this", "okay", "ok", "genau", "eben", "denn", "doch",
    "über", "ueber", "um", "bis", "pro", "je", "euro", "eur", "prozent", "uhr", "machen", "mache", "macht", "wollen",
    "will", "können", "kann", "müssen", "muss", "sollen", "soll", "nicht", "kein", "keine", "for", "with", "will",
];

fn words(s: &str) -> Vec<String> {
    s.to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_string)
        .collect()
}

/// Inhaltswörter: mindestens 3 Zeichen, keine Stoppwörter, keine reinen Zahlen
pub fn content_words(s: &str) -> Vec<String> {
    words(s)
        .into_iter()
        .filter(|w| {
            w.chars().count() >= 3 && !STOPWORDS.contains(&w.as_str()) && !w.chars().all(|c| c.is_numeric())
        })
        .collect()
}

/// Gleicher Stamm: gleich oder gemeinsamer Anfang ≥ 6 Zeichen („beschluss“ ~ „beschlossen“)
fn same_stem(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    let (ca, cb) = (a.chars().count(), b.chars().count());
    ca >= 6 && cb >= 6 && a.chars().take(6).eq(b.chars().take(6))
}

fn overlap(a: &[String], b: &[String]) -> usize {
    a.iter().filter(|w| b.iter().any(|x| same_stem(w, x))).count()
}

/// Sätze (an . ! ? … vor Leerraum oder Ende); „12. Januar“ und „1.500“ trennen nicht.
pub fn sentences(s: &str) -> Vec<String> {
    let chars: Vec<char> = s.chars().collect();
    let mut out = vec![];
    let mut cur = String::new();
    for (i, &ch) in chars.iter().enumerate() {
        cur.push(ch);
        if !".!?…".contains(ch) {
            continue;
        }
        let next = chars.get(i + 1);
        let prev = if i > 0 { chars.get(i - 1) } else { None };
        let at_boundary = next.is_none_or(|c| c.is_whitespace());
        let ordinal = ch == '.' && prev.is_some_and(|c| c.is_ascii_digit());
        if at_boundary && !ordinal {
            let t = cur.trim();
            if !t.is_empty() {
                out.push(t.to_string());
            }
            cur.clear();
        }
    }
    let t = cur.trim();
    if !t.is_empty() {
        out.push(t.to_string());
    }
    out
}

/// Ausdruck mit Wortgrenzen in kleingeschriebenem Text (`fixed` trifft nicht „prefixed“)
fn contains_phrase(lower: &str, phrase: &str) -> bool {
    let mut from = 0;
    while let Some(pos) = lower[from..].find(phrase) {
        let start = from + pos;
        let end = start + phrase.len();
        let before_ok = lower[..start].chars().next_back().is_none_or(|c| !c.is_alphanumeric());
        let after_ok = lower[end..].chars().next().is_none_or(|c| !c.is_alphanumeric());
        if before_ok && after_ok {
            return true;
        }
        from = start + phrase.chars().next().map_or(1, char::len_utf8);
    }
    false
}

pub const DECISION_CUES: &[&str] = &[
    "beschlossen", "entschieden", "vereinbart", "festgelegt", "machen wir", "wir machen", "einigen uns", "geeinigt",
    "abgemacht", "wir nehmen", "fixed", "agreed", "decided",
];

/// Zusagen in der ersten Person: Besitzer ist der Sprecher
pub const COMMITMENT_CUES: &[&str] = &[
    "ich kümmere mich", "kümmere mich", "ich schicke", "ich schick", "schicke ich", "ich mache", "mache ich",
    "ich melde mich", "melde mich", "ich schreibe", "ich bereite", "bereite ich", "ich organisiere", "ich buche",
    "ich frage", "frage ich", "ich kläre", "kläre ich", "ich prüfe", "prüfe ich", "ich übernehme", "übernehme ich",
    "ich besorge", "ich erstelle", "ich sende", "i will send", "i'll send", "will send", "i'll follow up",
];

/// Offene Punkte ohne Person (Besitzer unbekannt)
pub const OPEN_TASK_CUES: &[&str] = &["muss noch", "müssen noch", "bis freitag", "to-do", "todo", "action item", "follow up", "follow-up"];

const NOTE_TODO_PREFIXES: &[&str] = &["todo", "to-do", "to do", "[ ]", "→", "->", "aufgabe:", "action item"];

/// Was ein Satz hergibt (Mac `TranscriptStatement`). Fragen, Vermutungen und ein bloßes „Nein“ sind keine Aussage. Verneinungen
/// und Korrekturen („nicht 400, sondern 350 Euro“) gelten nur im Wortlaut, nie als Beschluss oder Aufgabe. Eine verneinte
/// Vermutung steht wie am Mac im Wortlaut bei der Notiz, zu der sie gehört, aber nie von sich aus unter „Nicht notiert“.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Statement {
    Clear,
    Verbatim,
    Doubt,
    None,
}

const NEGATIONS: &[&str] = &[
    "nicht", "nie", "niemals", "ohne", "nichts", "weder", "nirgends", "nix", "kaum", "sondern", "vertagt", "never", "not", "no",
    "don", "nothing",
];
const TENTATIVE: &[&str] = &[
    "glaube", "glauben", "vielleicht", "eventuell", "möglicherweise", "vermutlich", "wahrscheinlich", "falls", "wenn", "würde",
    "würden", "könnte", "könnten", "maybe", "might", "probably", "perhaps", "if",
];

fn statement(s: &str) -> Statement {
    let words = words(s);
    let any = |list: &[&str]| words.iter().any(|w| list.contains(&w.as_str()));
    if s.contains('?') || words.iter().all(|w| ["nein", "noch", "nicht", "nichts"].contains(&w.as_str())) {
        return Statement::None;
    }
    let negated = any(NEGATIONS) || words.iter().any(|w| w.starts_with("kein") || w.starts_with("niemand"));
    match (any(TENTATIVE), negated) {
        (true, true) => Statement::Doubt,
        (true, false) => Statement::None,
        (false, true) => Statement::Verbatim,
        (false, false) => Statement::Clear,
    }
}

pub fn is_decision(s: &str) -> bool {
    let l = s.to_lowercase();
    DECISION_CUES.iter().any(|c| contains_phrase(&l, c)) && statement(s) == Statement::Clear
}

fn is_first_person_commitment(s: &str) -> bool {
    let l = s.to_lowercase();
    COMMITMENT_CUES.iter().any(|c| contains_phrase(&l, c))
}

pub fn is_commitment(s: &str) -> bool {
    let l = s.to_lowercase();
    (is_first_person_commitment(s) || OPEN_TASK_CUES.iter().any(|c| contains_phrase(&l, c))) && statement(s) == Statement::Clear
}

fn is_note_todo(text: &str) -> bool {
    let l = text.trim().to_lowercase();
    NOTE_TODO_PREFIXES.iter().any(|p| l.starts_with(p))
}

fn trim_leading_zeros(digits: &str) -> String {
    let trimmed = digits.trim_start_matches('0');
    if trimmed.is_empty() { "0".into() } else { trimmed.into() }
}

/// Normalisiert eine Zahl auf ihren Wert: Tausenderpunkte/-kommas fallen weg („1.500“ = „1500“),
/// Dezimaltrenner bleiben als Punkt erhalten („3,5“ = „3.5“).
fn normalize_number(raw: &str) -> String {
    let mut groups = Vec::new();
    let mut seps = Vec::new();
    let mut cur = String::new();
    for ch in raw.chars() {
        if ch == '.' || ch == ',' {
            groups.push(std::mem::take(&mut cur));
            seps.push(ch);
        } else {
            cur.push(ch);
        }
    }
    groups.push(cur);
    if seps.is_empty() {
        return trim_leading_zeros(raw);
    }
    let has_dot = seps.contains(&'.');
    let has_comma = seps.contains(&',');
    let decimal_pos = if has_dot && has_comma {
        // Rechts steht das Dezimaltrennzeichen, links die Tausendergruppen („1.234,56“ / „1,234.56“).
        Some(seps.len() - 1)
    } else if seps.len() == 1 {
        let frac = &groups[1];
        let integer = &groups[0];
        let thousands = frac.len() == 3 && (1..=3).contains(&integer.len()) && integer != "0";
        if thousands { None } else { Some(0) }
    } else if groups[1..].iter().all(|g| g.len() == 3) {
        None
    } else {
        Some(seps.len() - 1)
    };
    match decimal_pos {
        None => trim_leading_zeros(&groups.concat()),
        Some(pos) => {
            let integer = trim_leading_zeros(&groups[..=pos].concat());
            let frac = groups[pos + 1..].concat();
            let frac = frac.trim_end_matches('0');
            if frac.is_empty() { integer } else { format!("{integer}.{frac}") }
        }
    }
}

/// Zahlen eines Texts, auf ihren Wert normalisiert („1.500“ = „1500“, „3,5“ = „3.5“), für den Zahlen-Abgleich
fn numbers(s: &str) -> Vec<String> {
    quantities(s).into_iter().map(|(value, _)| value).collect()
}

/// Zahlen mit Einheit, soweit eine dabeisteht: € und % in jeder Schreibweise, sonst das Wort hinter der Zahl („20 km“, „18 Uhr“)
fn quantities(s: &str) -> Vec<(String, Option<String>)> {
    let lower = s.to_lowercase();
    let digit = |i: usize| lower.as_bytes().get(i).is_some_and(u8::is_ascii_digit);
    let mut from = 0;
    let mut out = vec![];
    while let Some(start) = (from..lower.len()).find(|&i| digit(i)) {
        // Punkt und Komma gehören nur zwischen Ziffern zur Zahl.
        let inside = |i: usize| digit(i) || (matches!(lower.as_bytes().get(i), Some(b'.' | b',')) && digit(i + 1));
        let end = (start..).find(|&i| !inside(i)).unwrap_or(lower.len());
        let after = lower[end..].trim_start_matches(['.', ',', '-']).trim_start();
        let sign = |c: Option<char>| c.filter(|c| "€$£%".contains(*c)).map(String::from);
        let word: String = after.chars().take_while(|c| c.is_alphabetic()).collect();
        let unit = sign(after.chars().next()).or_else(|| sign(lower[..start].trim_end().chars().next_back())).or(match word.as_str() {
            "euro" | "eur" => Some("€".into()),
            "prozent" => Some("%".into()),
            "uhr" => Some(word),
            other => (!other.is_empty() && !STOPWORDS.contains(&other)).then_some(word),
        });
        out.push((normalize_number(&lower[start..end]), unit));
        from = end;
    }
    out
}

/// Gleicher Wert und, wenn die Notiz eine Einheit nennt, genau diese: „1.500 €“ belegt weder „1.500 Leute“ noch „die 1.500“.
fn shares_quantity(note: &[(String, Option<String>)], sentence: &str) -> bool {
    quantities(sentence).iter().any(|(value, unit)| note.iter().any(|(v, u)| v == value && (u.is_none() || u == unit)))
}

fn normalized_spaces(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn capitalized(s: &str) -> String {
    let mut c = s.chars();
    match c.next() {
        Some(f) => f.to_uppercase().collect::<String>() + c.as_str(),
        None => String::new(),
    }
}

// MARK: Beleg-Prüfung

/// Ein Beleg zählt nur, wenn das Segment existiert, Start und Sprecher stimmen und das Zitat wörtlich darin steht.
pub fn verify_ref(e: &EvidenceRef, segments: &[MeetingSegment]) -> bool {
    let Some(seg) = segments.get(e.segment_index) else {
        return false;
    };
    let quote = e.quote.trim();
    !quote.is_empty()
        && (seg.ts_sec - e.ts_sec).abs() < 1e-6
        // Ältere Synthesen nannten das Mikrofon „Du“.
        && (speaker_name(seg.speaker, is_room(segments)) == e.speaker || (seg.speaker == Speaker::Du && e.speaker == "Du"))
        && (seg.text.contains(quote) || normalized_spaces(&seg.text).contains(&normalized_spaces(quote)))
}

/// Jede Zahl der Aussage muss in einem Zitat vorkommen (kein erfundener Betrag, kein verschobenes Datum)
fn numbers_backed(text: &str, quotes: &[&str]) -> bool {
    let backed: HashSet<String> = quotes.iter().flat_map(|q| numbers(q)).collect();
    numbers(text).iter().all(|n| backed.contains(n))
}

fn item_verified(item: &EvidenceItem, segments: &[MeetingSegment]) -> bool {
    if item.text.trim().is_empty() || item.evidence.is_empty() || !item.evidence.iter().all(|e| verify_ref(e, segments)) {
        return false;
    }
    let quotes: Vec<&str> = item.evidence.iter().map(|e| e.quote.as_str()).collect();
    if !numbers_backed(&item.text, &quotes) {
        return false;
    }
    // Ein Beschluss braucht einen Beschluss im Zitat
    item.kind != EvidenceKind::Decision || quotes.iter().any(|q| is_decision(q))
}

/// Erzwingt die Beleg-Regel auf einem beliebigen Vorschlag (z. B. eines lokalen Modells): unbelegte Ergänzungen,
/// To-dos und nicht notierte Punkte fallen heraus und werden gezählt. Notizen behalten immer Lucas Wortlaut und Anker
/// aus `meeting.notes`, in deren Reihenfolge; unbekannte Notizen fallen weg.
pub fn enforce_evidence(candidate: MeetingSynthesis, meeting: &Meeting) -> MeetingSynthesis {
    let segs = &meeting.segments;
    let mut omitted = candidate.omitted_unverified_count;
    let mut by_note: HashMap<String, EnrichedNote> = HashMap::new();
    for n in candidate.enriched_notes {
        let key = meeting
            .notes
            .iter()
            .find(|l| (!n.note_id.is_empty() && l.id == n.note_id) || (n.note_id.is_empty() && l.text == n.note_text))
            .map(|l| l.id.clone());
        match key {
            Some(k) => {
                by_note.entry(k).or_insert(n);
            }
            None => omitted += n.additions.len(),
        }
    }
    let enriched_notes = meeting
        .notes
        .iter()
        .map(|line| {
            let mut additions = vec![];
            if let Some(n) = by_note.remove(&line.id) {
                for a in n.additions {
                    if item_verified(&a, segs) {
                        additions.push(a);
                    } else {
                        omitted += 1;
                    }
                }
            }
            EnrichedNote {
                note_id: line.id.clone(),
                note_text: line.text.clone(),
                anchor_sec: line.anchor_sec,
                additions,
            }
        })
        .collect();
    let mut todos = vec![];
    for t in candidate.todos {
        let ok = match &t.evidence {
            Some(e) => verify_ref(e, segs) && !t.text.trim().is_empty() && numbers_backed(&t.text, &[&e.quote]),
            // ohne Beleg nur Lucas eigene Zeile
            None => meeting.notes.iter().any(|n| n.text.trim() == t.text.trim() && !t.text.trim().is_empty()),
        };
        if ok {
            todos.push(t);
        } else {
            omitted += 1;
        }
    }
    let mut missed_points = vec![];
    for m in candidate.missed_points {
        let excerpt_backed = m.evidence.quote.contains(m.excerpt.trim()) || numbers_backed(&m.excerpt, &[&m.evidence.quote]);
        if verify_ref(&m.evidence, segs) && !m.excerpt.trim().is_empty() && excerpt_backed {
            missed_points.push(m);
        } else {
            omitted += 1;
        }
    }
    MeetingSynthesis {
        source: candidate.source,
        title_suggestion: candidate.title_suggestion,
        enriched_notes,
        todos,
        missed_points,
        omitted_unverified_count: omitted,
    }
}

// MARK: Synthese

struct Seg<'a> {
    index: usize,
    speaker: &'static str,
    seg: &'a MeetingSegment,
    mid: f64,
    end: f64,
    words: Vec<String>,
}

fn evidence(s: &Seg, quote: &str) -> EvidenceRef {
    EvidenceRef {
        segment_index: s.index,
        ts_sec: s.seg.ts_sec,
        speaker: s.speaker.to_string(),
        quote: quote.to_string(),
    }
}

/// Menschen tippen meist kurz nach dem Gesagten: davor zählt einfach, danach doppelt (Mac `NoteAnchoring.score`)
fn anchor_score(mid: f64, typed: f64) -> f64 {
    if mid <= typed {
        typed - mid
    } else {
        2. * (mid - typed)
    }
}

/// Segmente mit Wortüberlapp, bester zuerst, bei Gleichstand das spätere
fn rank<'a>(segs: &[&'a Seg<'a>], note_words: &[String]) -> Vec<&'a Seg<'a>> {
    if note_words.is_empty() {
        return vec![];
    }
    let mut hits: Vec<(usize, &Seg)> = segs
        .iter()
        .map(|s| (overlap(note_words, &s.words), *s))
        .filter(|(score, _)| *score > 0)
        .collect();
    hits.sort_by(|a, b| b.0.cmp(&a.0).then(b.1.seg.ts_sec.total_cmp(&a.1.seg.ts_sec)));
    hits.into_iter().map(|(_, s)| s).collect()
}

/// Satz ist durch die Notiz schon gesagt: alle Inhaltswörter stecken in der Notiz
fn covered_by(sentence: &str, note_words: &[String]) -> bool {
    let w = content_words(sentence);
    !w.is_empty() && w.iter().all(|x| note_words.iter().any(|n| same_stem(x, n)))
}

fn is_auto_title(m: &Meeting) -> bool {
    let t = m.title.trim();
    t.is_empty()
        || t == auto_title(m.started, "")
        || t.strip_prefix("Meeting ").is_some_and(|rest| {
            rest.len() == 5 && rest.as_bytes()[2] == b':' && rest.bytes().enumerate().all(|(i, b)| i == 2 || b.is_ascii_digit())
        })
}

fn keywords(texts: &[&str], n: usize) -> Vec<String> {
    let mut freq: BTreeMap<String, usize> = BTreeMap::new();
    for t in texts {
        for w in content_words(t) {
            if w.chars().count() >= 4 {
                *freq.entry(w).or_default() += 1;
            }
        }
    }
    let mut v: Vec<_> = freq.into_iter().collect();
    v.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
    v.into_iter().take(n).map(|(w, _)| w).collect()
}

/// Belegte, deterministische Notizen für ein Meeting. Kein Netz, kein Modell; das Ergebnis läuft zur Sicherheit durch
/// `enforce_evidence`.
pub fn synthesize(meeting: &Meeting) -> MeetingSynthesis {
    let room = is_room(&meeting.segments);
    let mut segs: Vec<Seg> = meeting
        .segments
        .iter()
        .enumerate()
        .filter(|(_, s)| !s.text.trim().is_empty() && s.ts_sec.is_finite())
        .map(|(index, seg)| {
            let end = seg.end_sec.filter(|e| e.is_finite() && *e >= seg.ts_sec).unwrap_or(seg.ts_sec);
            Seg {
                index,
                speaker: speaker_name(seg.speaker, room),
                seg,
                mid: (seg.ts_sec + end) / 2.,
                end,
                words: content_words(&seg.text),
            }
        })
        .collect();
    segs.sort_by(|a, b| a.seg.ts_sec.total_cmp(&b.seg.ts_sec).then(a.index.cmp(&b.index)));

    // 1. Fenster-Zugehörigkeit: jedes Segment gehört höchstens einer Notiz (der mit kleinstem Abstand)
    let mut owner: HashMap<usize, usize> = HashMap::new();
    for s in &segs {
        let best = meeting
            .notes
            .iter()
            .enumerate()
            .filter(|(_, n)| s.mid >= n.anchor_sec - WINDOW_BEFORE_SEC && s.mid <= n.anchor_sec + WINDOW_AFTER_SEC)
            .min_by(|a, b| anchor_score(s.mid, a.1.anchor_sec).total_cmp(&anchor_score(s.mid, b.1.anchor_sec)));
        if let Some((ni, _)) = best {
            owner.insert(s.index, ni);
        }
    }

    let mut used: HashSet<usize> = HashSet::new();
    let mut claimed_quotes: HashSet<(usize, String)> = HashSet::new();
    let mut enriched_notes = vec![];
    let mut todos: Vec<TodoItem> = vec![];
    let all: Vec<&Seg> = segs.iter().collect();

    for (ni, note) in meeting.notes.iter().enumerate() {
        let note_words = content_words(&note.text);
        let mine: Vec<&Seg> = segs.iter().filter(|s| owner.get(&s.index) == Some(&ni)).collect();
        // Eine Notiz nur aus Zahlen („1.500 €“) findet ihren Beleg über den gleichen Wert.
        let values = if note_words.is_empty() { quantities(&note.text) } else { vec![] };
        let mut ranked = rank(&mine, &note_words);
        if !values.is_empty() {
            ranked = mine.iter().copied().filter(|s| shares_quantity(&values, &s.seg.text)).collect();
            ranked.sort_by(|a, b| anchor_score(a.mid, note.anchor_sec).total_cmp(&anchor_score(b.mid, note.anchor_sec)));
        } else if ranked.is_empty() {
            // 2. ganzes Meeting (Beschluss, der drei Minuten später notiert wird)
            ranked = rank(&all, &note_words);
        }
        ranked.truncate(MAX_EVIDENCE_SEGMENTS);
        mine.iter().for_each(|s| {
            used.insert(s.index);
        });
        ranked.iter().for_each(|s| {
            used.insert(s.index);
        });

        let mut additions: Vec<EvidenceItem> = vec![];
        for s in &ranked {
            for sentence in sentences(&s.seg.text) {
                // Satz mit Notizwort, oder ein Beschluss im selben (über die Notiz gefundenen) Segment
                let related = if values.is_empty() {
                    overlap(&note_words, &content_words(&sentence)) > 0 || is_decision(&sentence)
                } else {
                    shares_quantity(&values, &sentence)
                };
                if !related {
                    continue;
                }
                let statement = statement(&sentence);
                if statement == Statement::None || (is_commitment(&sentence) && values.is_empty()) {
                    continue;
                }
                // „Budget nicht genehmigt“ sagt etwas anderes als die Notiz „Budget genehmigt“ und bleibt deshalb stehen.
                let covered = statement == Statement::Clear && covered_by(&sentence, &note_words);
                let same = additions.iter().position(|a| a.text == sentence);
                if !covered && same.is_none() && additions.len() >= MAX_ADDITIONS && statement == Statement::Clear {
                    continue;
                }
                // Eine Zusage belegt hier nur den notierten Wert. Als Aufgabe zählt sie trotzdem (Schritt 3).
                if !is_commitment(&sentence) {
                    claimed_quotes.insert((s.index, sentence.clone()));
                }
                if covered {
                    continue;
                }
                if let Some(same) = same {
                    additions[same].evidence.push(evidence(s, &sentence));
                    continue;
                }
                additions.push(EvidenceItem {
                    kind: if is_decision(&sentence) { EvidenceKind::Decision } else { EvidenceKind::Detail },
                    text: sentence.clone(),
                    evidence: vec![evidence(s, &sentence)],
                });
            }
        }

        if is_note_todo(&note.text) {
            // Lucas eigene To-do-Zeile; Beleg nur, wenn das Transkript dazu eine passende Zusage hat
            let ev = ranked.iter().find_map(|s| {
                sentences(&s.seg.text)
                    .into_iter()
                    .find(|x| is_commitment(x) && overlap(&note_words, &content_words(x)) > 0)
                    .map(|x| (s, x))
            });
            let owner = ev
                .as_ref()
                .filter(|(_, x)| is_first_person_commitment(x))
                .map(|(s, _)| s.speaker.to_string());
            if let Some((s, x)) = &ev {
                claimed_quotes.insert((s.index, x.clone()));
            }
            todos.push(TodoItem {
                text: note.text.clone(),
                owner,
                evidence: ev.map(|(s, x)| evidence(s, &x)),
                done: false,
            });
        }

        enriched_notes.push(EnrichedNote {
            note_id: note.id.clone(),
            note_text: note.text.clone(),
            anchor_sec: note.anchor_sec,
            additions,
        });
    }

    // 3. Zusagen im Transkript, nie erfunden
    for s in &segs {
        for sentence in sentences(&s.seg.text) {
            if !is_commitment(&sentence) || claimed_quotes.contains(&(s.index, sentence.clone())) {
                continue;
            }
            if todos.iter().any(|t| t.text == sentence) {
                continue;
            }
            claimed_quotes.insert((s.index, sentence.clone()));
            todos.push(TodoItem {
                owner: is_first_person_commitment(&sentence).then(|| s.speaker.to_string()),
                evidence: Some(evidence(s, &sentence)),
                text: sentence,
                done: false,
            });
        }
    }

    // 4. Nicht notiert: zusammenhängende, ungenutzte Teile (Abstand ≤ 90 s) mit Stichworten und wörtlichem Auszug
    let mut missed_points = vec![];
    let relevant: Vec<&Seg> = segs
        .iter()
        .filter(|s| !used.contains(&s.index) && s.words.len() >= GAP_MIN_WORDS)
        .collect();
    let mut groups: Vec<Vec<&Seg>> = vec![];
    for s in relevant {
        match groups.last_mut() {
            Some(g) if s.seg.ts_sec - g.last().map_or(f64::MIN, |l| l.end) <= GAP_JOIN_SEC => g.push(s),
            _ => groups.push(vec![s]),
        }
    }
    for g in groups {
        let texts: Vec<&str> = g.iter().map(|s| s.seg.text.as_str()).collect();
        let kw = keywords(&texts, 3);
        // Ein Beschluss in der Gruppe geht vor, sonst die erste noch freie Aussage. Fragen und Vermutungen sind keine.
        let pick = g
            .iter()
            .flat_map(|s| sentences(&s.seg.text).into_iter().map(move |x| (*s, x)))
            .filter(|(s, x)| matches!(statement(x), Statement::Clear | Statement::Verbatim) && !claimed_quotes.contains(&(s.index, x.clone())))
            .fold(None::<(&Seg, String)>, |best, cur| match best {
                Some(b) if is_decision(&b.1) || !is_decision(&cur.1) => Some(b),
                _ => Some(cur),
            });
        let Some((s, quote)) = pick else { continue };
        let decision = is_decision(&quote);
        let mut heading = kw.iter().map(|w| capitalized(w)).collect::<Vec<_>>().join(", ");
        if decision {
            heading = if heading.is_empty() { "Beschluss".into() } else { format!("Beschluss · {heading}") };
        }
        claimed_quotes.insert((s.index, quote.clone()));
        g.iter().for_each(|s| {
            used.insert(s.index);
        });
        missed_points.push(MissedPoint {
            heading,
            excerpt: quote.clone(),
            evidence: evidence(s, &quote),
        });
    }
    // Beschlüsse, die weder als Ergänzung noch als Thema auftauchen, gehen nicht verloren
    for s in &segs {
        for sentence in sentences(&s.seg.text) {
            if is_decision(&sentence) && !claimed_quotes.contains(&(s.index, sentence.clone())) {
                claimed_quotes.insert((s.index, sentence.clone()));
                missed_points.push(MissedPoint {
                    heading: "Beschluss".into(),
                    excerpt: sentence.clone(),
                    evidence: evidence(s, &sentence),
                });
            }
        }
    }
    missed_points.sort_by(|a, b| a.evidence.ts_sec.total_cmp(&b.evidence.ts_sec));

    let title_suggestion = if !is_auto_title(meeting) {
        meeting.title.clone()
    } else if let Some(n) = meeting
        .notes
        .iter()
        .find(|n| !is_note_todo(&n.text) && n.text.chars().filter(|c| c.is_alphanumeric()).count() >= 4)
    {
        n.text.trim().chars().take(80).collect()
    } else {
        let texts: Vec<&str> = segs.iter().map(|s| s.seg.text.as_str()).collect();
        let kw = keywords(&texts, 2);
        if kw.is_empty() {
            meeting.title.clone()
        } else {
            kw.iter().map(|w| capitalized(w)).collect::<Vec<_>>().join(" & ")
        }
    };

    enforce_evidence(
        MeetingSynthesis {
            source: SOURCE_LOCAL.into(),
            title_suggestion,
            enriched_notes,
            todos,
            missed_points,
            omitted_unverified_count: 0,
        },
        meeting,
    )
}

/// Markdown-Abschnitte der Synthese (Ergänzt, Beschluss, To-dos, Nicht notiert) mit Zeitstempel der Belege
pub fn to_markdown(s: &MeetingSynthesis) -> String {
    fn stamp(t: f64) -> String {
        let s = t.max(0.) as u64;
        if s >= 3600 {
            format!("{}:{:02}:{:02}", s / 3600, (s % 3600) / 60, s % 60)
        } else {
            format!("{:02}:{:02}", s / 60, s % 60)
        }
    }
    let mut out = String::from("## Notizen\n\n");
    for n in &s.enriched_notes {
        out.push_str(&format!("- [{}] {}\n", stamp(n.anchor_sec), n.note_text));
        for a in &n.additions {
            let label = match a.kind {
                EvidenceKind::Detail => "Ergänzt",
                EvidenceKind::Decision => "Beschluss",
            };
            let at = a.evidence.first().map(|e| format!(" [{} {}]", stamp(e.ts_sec), e.speaker)).unwrap_or_default();
            out.push_str(&format!("  - {label}: {}{at}\n", a.text));
        }
    }
    if !s.todos.is_empty() {
        out.push_str("\n## To-dos\n\n");
        for t in &s.todos {
            let owner = t.owner.as_ref().map(|o| format!(" ({o})")).unwrap_or_default();
            let at = t.evidence.as_ref().map(|e| format!(" [{}]", stamp(e.ts_sec))).unwrap_or_default();
            out.push_str(&format!("- [{}] {}{owner}{at}\n", if t.done { "x" } else { " " }, t.text));
        }
    }
    if !s.missed_points.is_empty() {
        out.push_str("\n## Nicht notiert\n\n");
        for m in &s.missed_points {
            out.push_str(&format!("- **{}**: „{}“ [{} {}]\n", m.heading, m.excerpt, stamp(m.evidence.ts_sec), m.evidence.speaker));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::meetings::{MeetingPrivacy, MeetingSegment};

    fn seg(ts: f64, speaker: Speaker, text: &str) -> MeetingSegment {
        MeetingSegment::new(ts, ts + 10., speaker, text.into())
    }

    fn meeting() -> Meeting {
        let mut m = Meeting::new(MeetingPrivacy::Local, 0.);
        m.segments = vec![
            seg(0., Speaker::Gegenüber, "Hallo zusammen, schön dass es klappt."),
            seg(30., Speaker::Gegenüber, "Das Budget für den Yogakurs liegt bei 1.500 Euro. Für den Yogakurs haben wir beschlossen, im Mai zu starten."),
            seg(60., Speaker::Du, "Ich schicke dir das Angebot bis Freitag."),
            seg(400., Speaker::Gegenüber, "Außerdem sollten wir die Webseite überarbeiten, die Startseite wirkt veraltet und Kunden finden Preise nicht."),
        ];
        m.notes = vec![NoteLine { id: "n1".into(), text: "Budget Yogakurs".into(), anchor_sec: 45. }];
        m
    }

    #[test]
    fn anchor_locks_on_first_character() {
        let mut notes = vec![];
        let first = upsert_note(&mut notes, None, "B", 12.5).unwrap();
        let edited = upsert_note(&mut notes, Some(&first.id), "Budget klären", 99.).unwrap();
        assert_eq!(edited.anchor_sec, 12.5);
        assert_eq!(notes.len(), 1);
        assert!(upsert_note(&mut notes, None, "  ", 5.).is_none());
        assert!(upsert_note(&mut notes, Some(&first.id), "", 120.).is_none());
        assert!(notes.is_empty());
        let named = upsert_note(&mut notes, Some("../x"), "x", f64::NAN).unwrap();
        assert_ne!(named.id, "../x");
        assert_eq!(named.anchor_sec, 0.);
    }

    #[test]
    fn synthesis_is_evidence_backed() {
        let m = meeting();
        let s = synthesize(&m);
        assert_eq!(s.source, "local");
        assert_eq!(s.enriched_notes.len(), 1);
        let n = &s.enriched_notes[0];
        assert_eq!(n.note_text, "Budget Yogakurs");
        assert_eq!(n.anchor_sec, 45.);
        assert!(!n.additions.is_empty());
        for a in &n.additions {
            assert!(item_verified(a, &m.segments), "{a:?}");
        }
        assert!(n.additions.iter().any(|a| a.text.contains("1.500")));
        let decision = n.additions.iter().find(|a| a.kind == EvidenceKind::Decision).expect("Beschluss");
        assert_eq!(decision.evidence[0].segment_index, 1);
        assert_eq!(decision.evidence[0].speaker, "Gegenüber");
        let todo = s.todos.iter().find(|t| t.text.contains("Angebot")).unwrap();
        assert_eq!(todo.owner.as_deref(), Some("Ich"));
        assert_eq!(todo.evidence.as_ref().unwrap().ts_sec, 60.);
        let missed = s.missed_points.iter().find(|p| p.excerpt.contains("Webseite")).unwrap();
        assert_eq!(missed.evidence.segment_index, 3);
        assert!(!missed.heading.is_empty());
        assert_eq!(s.omitted_unverified_count, 0);
        assert_eq!(s.title_suggestion, "Budget Yogakurs");
        let md = to_markdown(&s);
        assert!(md.contains("Beschluss:") && md.contains("## To-dos") && md.contains("## Nicht notiert"));
    }

    #[test]
    fn unverified_claims_are_dropped_and_counted() {
        let m = meeting();
        let bad_ref = EvidenceRef { segment_index: 1, ts_sec: 30., speaker: "Gegenüber".into(), quote: "Budget 9.999 Euro".into() };
        let wrong_speaker = EvidenceRef { segment_index: 1, ts_sec: 30., speaker: "Du".into(), quote: "Das Budget".into() };
        let good = EvidenceRef { segment_index: 1, ts_sec: 30., speaker: "Gegenüber".into(), quote: "Das Budget für den Yogakurs liegt bei 1.500 Euro.".into() };
        let candidate = MeetingSynthesis {
            source: SOURCE_LOCAL_LLM.into(),
            title_suggestion: "Yoga".into(),
            enriched_notes: vec![
                EnrichedNote {
                    note_id: "n1".into(),
                    note_text: "vom Modell umgeschrieben".into(),
                    anchor_sec: 999.,
                    additions: vec![
                        EvidenceItem { kind: EvidenceKind::Detail, text: "Budget 9.999 €".into(), evidence: vec![bad_ref] },
                        EvidenceItem { kind: EvidenceKind::Detail, text: "Budget".into(), evidence: vec![wrong_speaker] },
                        EvidenceItem { kind: EvidenceKind::Detail, text: "Budget 2.000 €".into(), evidence: vec![good.clone()] },
                        EvidenceItem { kind: EvidenceKind::Decision, text: "Budget 1.500 €".into(), evidence: vec![good.clone()] },
                        EvidenceItem { kind: EvidenceKind::Detail, text: "Budget 1.500 €".into(), evidence: vec![good.clone()] },
                        EvidenceItem { kind: EvidenceKind::Detail, text: "ohne Beleg".into(), evidence: vec![] },
                    ],
                },
                EnrichedNote { note_id: "fremd".into(), note_text: "x".into(), anchor_sec: 1., additions: vec![EvidenceItem { kind: EvidenceKind::Detail, text: "y".into(), evidence: vec![good.clone()] }] },
            ],
            todos: vec![
                TodoItem { text: "Erfundene Aufgabe".into(), owner: None, evidence: None, done: false },
                TodoItem { text: "Angebot schicken".into(), owner: Some("Du".into()), evidence: Some(EvidenceRef { segment_index: 2, ts_sec: 60., speaker: "Du".into(), quote: "Ich schicke dir das Angebot".into() }), done: false },
                TodoItem { text: "Angebot".into(), owner: None, evidence: Some(EvidenceRef { segment_index: 42, ts_sec: 0., speaker: "Du".into(), quote: "x".into() }), done: false },
            ],
            missed_points: vec![MissedPoint { heading: "Erfunden".into(), excerpt: "Gehalt 5.000".into(), evidence: EvidenceRef { segment_index: 3, ts_sec: 400., speaker: "Gegenüber".into(), quote: "Gehalt 5.000".into() } }],
            omitted_unverified_count: 0,
        };
        let s = enforce_evidence(candidate, &m);
        assert_eq!(s.enriched_notes[0].note_text, "Budget Yogakurs", "Wortlaut bleibt heilig");
        assert_eq!(s.enriched_notes[0].anchor_sec, 45.);
        assert_eq!(s.enriched_notes[0].additions.len(), 1);
        assert_eq!(s.enriched_notes[0].additions[0].text, "Budget 1.500 €");
        assert_eq!(s.todos.len(), 1);
        assert!(s.missed_points.is_empty());
        // 5 Ergänzungen + 1 fremde Notiz + 2 To-dos + 1 Punkt
        assert_eq!(s.omitted_unverified_count, 9);
    }

    #[test]
    fn cues_respect_word_boundaries() {
        assert!(is_decision("We agreed on Monday"));
        assert!(!is_decision("The prefixed value"));
        assert!(is_decision("Das ist fixed."));
        assert!(is_commitment("Action item: Slides an Sam"));
        assert!(!is_commitment("Wir reden über Musik"));
        assert_eq!(numbers("1.500 Euro, 12. Mai, 3,5 %"), vec!["1500", "12", "3.5"]);
        assert_eq!(sentences("Am 12. Januar. Dann 1.500 Euro! Ok"), vec!["Am 12. Januar.", "Dann 1.500 Euro!", "Ok"]);
    }

    /// Sätze aus den Mac-Tests zu #291
    #[test]
    fn questions_guesses_and_negations_never_become_decisions_or_todos() {
        let note = |text: &str, sentence: &str| {
            let mut m = Meeting::new(MeetingPrivacy::Local, 0.);
            m.segments = vec![seg(5., Speaker::Du, sentence)];
            m.notes = vec![NoteLine { id: "n".into(), text: text.into(), anchor_sec: 10. }];
            synthesize(&m)
        };
        for sentence in [
            "Ich schicke das Angebot nicht.",
            "Ich schicke keine Rechnung zum Angebot.",
            "Wir haben entschieden, das Angebot nicht zu verlängern.",
            "Wir haben das Angebot beschlossen, die Freigabe aber vertagt.",
            "Ich schicke dir das Angebot nicht bis Freitag, sondern bis Montag.",
            "Niemand hat das Angebot beschlossen.",
            "Vielleicht schicke ich das Angebot nicht.",
        ] {
            for s in [note("Angebot", sentence), note("Angebot beschlossen verlängern", sentence), note("todo Angebot schicken", sentence)] {
                let added: Vec<_> = s.enriched_notes[0].additions.iter().map(|a| (a.kind, a.text.as_str(), a.evidence[0].quote.as_str())).collect();
                assert_eq!(added, [(EvidenceKind::Detail, sentence, sentence)], "nur im Wortlaut");
                assert!(s.todos.iter().all(|t| t.evidence.is_none() && t.owner.is_none()), "{s:?}");
            }
        }
        for sentence in ["Schicke ich das Angebot bis Freitag?", "Ist das Angebot nicht beschlossen?", "Vielleicht übernehme ich das Angebot.", "Vermutlich schicke ich das Angebot bis Freitag.", "Falls das Angebot passt, machen wir das.", "Ich glaube, wir haben das Angebot beschlossen."] {
            let s = note("Angebot", sentence);
            assert!(s.enriched_notes[0].additions.is_empty() && s.todos.is_empty(), "{sentence}: {s:?}");
        }
        assert!(is_commitment("Ich schicke das Angebot bis Freitag.") && is_decision("Wir haben den Start beschlossen."));
    }

    #[test]
    fn a_note_of_only_numbers_points_to_who_said_the_value() {
        let mut m = Meeting::new(MeetingPrivacy::Local, 0.);
        m.segments = vec![
            seg(5., Speaker::Gegenüber, "Wir sind 1.500 Leute. Die Miete liegt bei 1500 Euro."),
            seg(20., Speaker::Du, "Im Juni sind es 15 Prozent."),
        ];
        m.notes = vec![NoteLine { id: "n".into(), text: "1.500 €".into(), anchor_sec: 15. }, NoteLine { id: "o".into(), text: "99 €".into(), anchor_sec: 30. }];
        let s = synthesize(&m);
        let added: Vec<_> = s.enriched_notes[0].additions.iter().map(|a| (a.text.as_str(), a.evidence[0].ts_sec, a.evidence[0].speaker.as_str())).collect();
        assert_eq!(added, [("Die Miete liegt bei 1500 Euro.", 5., "Gegenüber")], "„Wir sind 1.500 Leute.“ ist kein Beleg");
        assert!(s.enriched_notes[1].additions.is_empty(), "kein Beleg für einen Wert, den niemand nannte");
        let unit = |u: &str| Some(u.to_string());
        assert_eq!(quantities("€ 20 netto, 3,5 % und 18 Uhr"), [("20".into(), unit("€")), ("3.5".into(), unit("%")), ("18".into(), unit("uhr"))]);
        // Mit Einheit in der Notiz passt nur dieselbe, ohne passt jede.
        for (note, sentence, fits) in [
            ("1.500 €", "Wir sind 1.500 Leute.", false),
            ("1.500 €", "Es waren 1.500.", false),
            ("1.500 €", "Das sind 1.500 Europäer.", false),
            ("1.500 €", "Das kostet 1.500 $ im Jahr.", false),
            ("1.500 €", "Die 1.500-Euro-Rechnung ist da.", true),
            ("20 km", "Wir sind 20 Leute.", false),
            ("20 km", "Das sind 20 km.", true),
            ("15 %", "Um 15 Uhr.", false),
            ("1.500", "Wir sind 1.500 Leute.", true),
            ("15 und 20", "Wir sind 20 Leute.", true),
        ] {
            assert_eq!(shares_quantity(&quantities(note), sentence), fits, "{note} / {sentence}");
        }
    }

    #[test]
    fn a_promise_that_backs_an_amount_stays_a_task() {
        let mut m = Meeting::new(MeetingPrivacy::Local, 0.);
        let promise = "Ich schicke dir die Rechnung über 500 Euro bis Freitag.";
        m.segments = vec![seg(5., Speaker::Du, promise), seg(9., Speaker::Gegenüber, "Danke, das hilft uns weiter.")];
        m.notes = vec![NoteLine { id: "n".into(), text: "500 €".into(), anchor_sec: 10. }];
        let s = synthesize(&m);
        let added: Vec<_> = s.enriched_notes[0].additions.iter().map(|a| (a.text.as_str(), a.evidence[0].ts_sec)).collect();
        assert_eq!(added, [(promise, 5.)], "Beleg zum Betrag");
        let todos: Vec<_> = s.todos.iter().map(|t| (t.text.as_str(), t.evidence.as_ref().unwrap().quote.as_str())).collect();
        assert_eq!(todos, [(promise, promise)], "die Zusage bleibt eine Aufgabe, genau einmal");
        assert!(s.missed_points.is_empty(), "{:?}", s.missed_points);
    }

    #[test]
    fn a_question_or_guess_is_never_listed_as_a_missed_point() {
        let mut m = Meeting::new(MeetingPrivacy::Local, 0.);
        let missed = |m: &Meeting| synthesize(m).missed_points.into_iter().map(|p| p.excerpt).collect::<Vec<_>>();
        let question = "Kommt die Lieferung der neuen Hantelbänke pünktlich im Januar ins Studio?";
        let guess = "Vermutlich kommt die Lieferung der neuen Hantelbänke pünktlich im Januar.";
        m.segments = vec![seg(5., Speaker::Du, question), seg(20., Speaker::Gegenüber, guess)];
        assert!(missed(&m).is_empty(), "{:?}", missed(&m));
        for negated in ["Ich glaube nicht, dass wir die Lieferung der neuen Hantelbänke bis Januar pünktlich ins Studio schaffen.", "Vermutlich nicht am Montag, die Lieferung der Hantelbänke dauert länger."] {
            let mut m = m.clone();
            m.segments = vec![seg(5., Speaker::Du, negated)];
            assert!(missed(&m).is_empty(), "{:?}", missed(&m));
        }
        let answer = "Die Hantelbänke kommen laut Spedition Anfang Februar direkt ins Studio.";
        m.segments.push(seg(30., Speaker::Gegenüber, answer));
        assert_eq!(missed(&m), [answer]);
    }

    #[test]
    fn a_repeated_sentence_collects_all_its_evidence() {
        let mut m = Meeting::new(MeetingPrivacy::Local, 0.);
        m.segments = vec![seg(5., Speaker::Du, "Der Vertrag läuft bis Mai."), seg(20., Speaker::Gegenüber, "Der Vertrag läuft bis Mai.")];
        m.notes = vec![NoteLine { id: "n".into(), text: "Vertrag".into(), anchor_sec: 25. }];
        let s = synthesize(&m);
        assert_eq!(s.enriched_notes[0].additions.len(), 1);
        assert_eq!(s.enriched_notes[0].additions[0].evidence.len(), 2);
        assert!(s.missed_points.is_empty());
    }

    #[test]
    fn decimal_numbers_keep_their_value_in_backing_check() {
        assert_eq!(numbers("3,5 %"), vec!["3.5"]);
        assert_eq!(numbers("3.5 %"), vec!["3.5"]);
        assert_eq!(numbers("1,50 €"), vec!["1.5"], "nachlaufende Nullen sind wertgleich");
        assert_eq!(numbers("1.234,56 €"), vec!["1234.56"]);
        assert_eq!(numbers("1,234.56 €"), vec!["1234.56"]);
        assert_eq!(numbers("1.500.000"), vec!["1500000"]);
        assert!(!numbers_backed("35 %", &["3,5 %"]), "35 % ist nicht 3,5 %");
        assert!(numbers_backed("3,5 %", &["Der Anteil liegt bei 3,5 %"]));
        assert!(numbers_backed("3.5 %", &["Der Anteil liegt bei 3,5 %"]));
        assert!(!numbers_backed("3,5 %", &["Der Anteil liegt bei 35 %"]));
    }

    #[test]
    fn empty_meeting_and_global_fallback() {
        let mut m = Meeting::new(MeetingPrivacy::Standard, 0.);
        let s = synthesize(&m);
        assert!(s.enriched_notes.is_empty() && s.todos.is_empty() && s.missed_points.is_empty());
        m.segments = vec![seg(10., Speaker::Du, "Den Vertrag haben wir entschieden zu kündigen.")];
        m.notes = vec![NoteLine { id: "a".into(), text: "Vertrag".into(), anchor_sec: 900. }, NoteLine { id: "b".into(), text: "todo Rechnung prüfen".into(), anchor_sec: 950. }];
        let s = synthesize(&m);
        assert_eq!(s.enriched_notes[0].additions[0].kind, EvidenceKind::Decision, "global gefunden, obwohl weit weg notiert");
        assert_eq!(s.todos[0].text, "todo Rechnung prüfen");
        assert!(s.todos[0].evidence.is_none());
        assert_eq!(s.omitted_unverified_count, 0);
    }
}
