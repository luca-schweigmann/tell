//! Begriffe einrasten (Glossar + Bildschirm) auf den Erkennungstext, deterministisch und ohne Modell.
//! 1:1-Port von `TermSnapper.swift` (und damit von `daemon/postprocess.snap_terms`): gleiche Regeln, Schwellen, Ergebnisse.
//!
//! Genauigkeit vor Trefferquote: ein verpasster Begriff kostet eine Korrektur, ein verändertes Alltagswort verfälscht das
//! Diktat still. Nur die getroffenen Wörter ändern sich; Satzzeichen, Umbrüche und Zusammensetzungen bleiben.

use crate::text_kit::*;
use crate::wordlists::{COMMON_WORDS, FUNCTION_WORDS};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Range;
use std::sync::{Arc, OnceLock};

const MIN_FUZZY: usize = 5;
const PHON_NEED: f64 = 0.86;
const PHON_TIGHT: f64 = 0.93;
const SPELL_NEED: f64 = 0.72;
const LEN_MIN: f64 = 0.75;
const LEN_MAX: f64 = 1.35;
const INFLECTION_TAIL: usize = 2;

type Scalars = Vec<char>;
type PhonKey = (Scalars, Scalars);

fn function_words() -> &'static HashSet<&'static str> {
    static S: OnceLock<HashSet<&'static str>> = OnceLock::new();
    S.get_or_init(|| FUNCTION_WORDS.split_whitespace().collect())
}

fn common_words() -> &'static HashSet<&'static str> {
    static S: OnceLock<HashSet<&'static str>> = OnceLock::new();
    S.get_or_init(|| {
        let mut s: HashSet<&'static str> = function_words().clone();
        s.extend(COMMON_WORDS.split_whitespace());
        s
    })
}

// MARK: Begriffe

pub(crate) struct Term {
    pub term: String,
    pub term_scalars: Scalars,
    pub key: Scalars,
    pub parts: Vec<Scalars>,
    pub digits: Vec<String>,
    pub own_words: HashSet<String>,
    pub distinctive: bool,
    pub casing: bool,
    pub from_screen: bool,
    pub label: bool,
    pub fuzzy: bool,
    pub phon_key: PhonKey,
}

impl Term {
    /// `in_glossary`: Ein eigener Begriff bleibt auch dann einer, wenn er gerade auf dem Bildschirm steht („LUMA“).
    fn new(term: &str, from_screen: bool, in_glossary: bool) -> Term {
        let term_scalars: Scalars = term.chars().collect();
        let words: Vec<&str> = term.split(is_space).filter(|w| !w.is_empty()).collect();
        let mut ps: Vec<String> = Vec::new();
        for w in split_space_hyphen(&term_scalars) {
            ps.extend(term_parts(&w));
        }
        let letters: Scalars = term_scalars.iter().copied().filter(|c| is_alpha(*c)).collect();
        let camel = is_camel(&term_scalars);
        let letters_string = chars_to_string(&letters);
        let caps = letters.len() >= 3 && letters_string == letters_string.to_uppercase();
        let proper = words.len() > 1
            && words.iter().all(|w| w.chars().next().map(|c| is_upper(c) || is_decimal(c)).unwrap_or(false))
            && !function_words().contains(casefold(words[0]).as_str());
        let key = collapse(&[term]);
        let parts = ps.iter().map(|p| casefold(p).chars().collect()).collect();
        let digits = digit_runs(&term_scalars);
        let own_words = if words.len() > 1 { words.iter().map(|w| casefold(w)).collect() } else { HashSet::new() };
        let distinctive = camel || caps || proper || !digits.is_empty() || term.contains('-');
        let casing = distinctive || (starts_upper(&term_scalars) && key.len() >= 5);
        let label = from_screen
            && !in_glossary
            && caps
            && is_alpha_string(term)
            && term_scalars.iter().any(|c| "AEIOUÄÖÜ".contains(*c));
        let fuzzy = key.len() >= MIN_FUZZY && !label;
        let phon_key = phon_pair(&key);
        Term { term: term.to_string(), term_scalars, key, parts, digits, own_words, distinctive, casing, from_screen, label, fuzzy, phon_key }
    }
}

#[derive(Default)]
struct Index {
    exact: HashMap<Scalars, Arc<Term>>,
    key_lengths: HashSet<usize>,
    fuzzy: HashMap<Option<char>, Vec<Arc<Term>>>,
    /// Verhörte Fassung (klein) → Kurzname, der gerade auf dem Bildschirm steht
    short_names: HashMap<String, Arc<Term>>,
    window: usize,
}

/// Nur bekannte Namensvarianten: Ein allgemeiner Edit-Abstand träfe schon „im“ oder „Ton“.
const SHORT_VARIANTS: [(&str, &[&str]); 13] = [
    ("Tim", &["Timm", "Thim", "Tym"]),
    ("Tom", &["Thom", "Tomm"]),
    ("Max", &["Maks"]),
    ("Lia", &["Liah", "Lya"]),
    ("Ben", &["Benn"]),
    ("Kai", &["Kay", "Cai"]),
    ("Lena", &["Leena"]),
    ("Finn", &["Fynn"]),
    ("Luis", &["Luiz"]),
    ("Mia", &["Miah"]),
    ("Luca", &["Luka"]),
    ("Jan", &["Jann"]),
    ("Nils", &["Niels"]),
];

fn build_index(terms: &[String], screen: &HashSet<&str>, glossary: &[String]) -> Index {
    let glossary: HashSet<&str> = glossary.iter().map(String::as_str).collect();
    let mut idx = Index::default();
    let mut max_parts = 1usize;
    for t in terms {
        let scalars: Scalars = t.chars().collect();
        if !is_term_shaped(&scalars) {
            continue; // „C++“, „a/b“, „foo_bar“: spricht niemand
        }
        let x = Arc::new(Term::new(t, screen.contains(t.as_str()), glossary.contains(t.as_str())));
        if x.key.len() < 3 || !x.key.iter().any(|c| is_alpha(*c)) || idx.exact.contains_key(&x.key) {
            continue; // erster gewinnt: Glossar
        }
        idx.exact.insert(x.key.clone(), x.clone());
        idx.key_lengths.insert(x.key.len());
        max_parts = max_parts.max(x.parts.len());
        if x.fuzzy {
            idx.fuzzy.entry(x.phon_key.0.first().copied()).or_default().push(x);
        }
    }
    for (name, variants) in SHORT_VARIANTS.iter().filter(|(name, _)| screen.contains(name)) {
        let Some(target) = idx.exact.get(&collapse(&[name])).filter(|t| t.term == *name).cloned() else { continue };
        // Ein zweites Homophon (Glossar oder Bildschirm) sperrt: Dann ist nicht klar, wer gemeint ist.
        if idx.exact.values().any(|t| !Arc::ptr_eq(t, &target) && t.phon_key.0 == target.phon_key.0) {
            continue;
        }
        for variant in *variants {
            if phon_pair(&variant.chars().collect::<Vec<_>>()).0 == target.phon_key.0 {
                idx.short_names.insert(variant.to_lowercase(), target.clone());
            }
        }
    }
    idx.window = if idx.exact.is_empty() { 0 } else { max_parts.saturating_add(1).min(5).max(3) };
    idx
}

/// Ein Atom des Texts mit allem, was die Regeln je Fenster brauchen (einmal je Wort berechnet)
struct Atom {
    range: Range<usize>,
    low: String,
    low_scalars: Scalars,
    key: Scalars,
    digits: Vec<String>,
    upper_start: bool,
}

// MARK: Einrasten

/// Ergebnis von `snap`: Text und die kanonischen Begriffe, die den Text verändert haben (Textreihenfolge, je einmal)
pub struct SnapResult {
    pub text: String,
    pub snapped: Vec<String>,
}

pub fn snap(text: &str, terms: &[String], screen: &[String]) -> SnapResult {
    snap_with_glossary(text, terms, screen, &[], &BTreeMap::new())
}

/// `terms` enthält Glossar und Bildschirm, `glossary` nur die eigenen Begriffe. Ziele gelernter `aliases` sind so gewollt und
/// werden nie zum ähnlich klingenden Kurznamen.
pub fn snap_with_glossary(text: &str, terms: &[String], screen: &[String], glossary: &[String], aliases: &BTreeMap<String, String>) -> SnapResult {
    let unchanged = || SnapResult { text: text.to_string(), snapped: vec![] };
    if text.is_empty() || terms.is_empty() {
        return unchanged();
    }
    let screen_set: HashSet<&str> = screen.iter().map(|s| s.as_str()).collect();
    let index = build_index(terms, &screen_set, glossary);
    let s: Scalars = text.chars().collect();
    let ranges = atoms_of(&s);
    if index.exact.is_empty() || ranges.is_empty() {
        return unchanged();
    }
    let atoms: Vec<Atom> = ranges
        .iter()
        .map(|r| {
            let slice = &s[r.clone()];
            let low = casefold(&chars_to_string(slice));
            let low_scalars: Scalars = low.chars().collect();
            Atom {
                range: r.clone(),
                key: low_scalars.iter().copied().filter(|c| is_alnum(*c)).collect(),
                low_scalars,
                low,
                digits: digit_runs(slice),
                upper_start: is_upper(s[r.start]),
            }
        })
        .collect();
    let n = atoms.len();
    let mut joined = vec![false; n];
    for k in 0..n.saturating_sub(1) {
        joined[k] = is_gap(&s[atoms[k].range.end..atoms[k + 1].range.start]);
    }
    let mut used = spelled_out(&s, &ranges, &joined);
    let mut edits: Vec<(usize, usize, String)> = Vec::new();
    let mut phon = PhonCache::default();

    // freie Wortfenster ab Atom i: (Ende, Schlüssel)
    let spans = |i: usize, used: &[bool]| -> Vec<(usize, Scalars)> {
        let mut out = Vec::new();
        let mut j = i;
        let mut key: Scalars = Vec::new();
        while j < n && j - i < index.window && !used[j] && (j == i || joined[j - 1]) {
            key.extend_from_slice(&atoms[j].key);
            j += 1;
            out.push((j, key.clone()));
        }
        out
    };
    let take = |i: usize, j: usize, term: Option<&Term>, used: &mut [bool], edits: &mut Vec<(usize, usize, String)>| {
        for k in i..j {
            used[k] = true;
        }
        let a = atoms[i].range.start;
        let b = atoms[j - 1].range.end;
        if let Some(term) = term {
            if s[a..b] != term.term_scalars[..] {
                edits.push((a, b, term.term.clone()));
            }
        }
    };
    let digits_of = |i: usize, j: usize| -> Vec<String> { atoms[i..j].iter().flat_map(|a| a.digits.iter().cloned()).collect() };

    for i in 0..n {
        if used[i] {
            continue;
        }
        for (j, key) in spans(i, &used).into_iter().rev() {
            if !index.key_lengths.contains(&key.len()) {
                continue;
            }
            let Some(x) = index.exact.get(&key) else { continue };
            let a = atoms[i].range.start;
            let b = atoms[j - 1].range.end;
            if s[a..b] == x.term_scalars[..] {
                take(i, j, None, &mut used, &mut edits);
                break;
            }
            if digits_of(i, j) != x.digits || in_path(&s, a, b) {
                continue;
            }
            let gaps: Vec<String> = (i..j - 1).map(|k| chars_to_string(&s[atoms[k].range.end..atoms[k + 1].range.start])).collect();
            if exact_ok(&atoms[i..j], x, &gaps) && !splits_compound(&s, &ranges, i, j, x) {
                take(i, j, Some(x), &mut used, &mut edits);
                break;
            }
            if j - i == 1 {
                take(i, j, None, &mut used, &mut edits); // das Wort ist so, wie gesagt, ein Begriff: kein Fuzzy
                break;
            }
        }
    }
    if !index.short_names.is_empty() {
        let protected: HashSet<String> = aliases
            .values()
            .flat_map(|v| v.to_lowercase().split(|c| !is_alpha(c)).map(str::to_string).collect::<Vec<_>>())
            .collect();
        for i in 0..n {
            let atom = &atoms[i];
            let (a, b) = (atom.range.start, atom.range.end);
            if used[i] || !atom.upper_start || common_words().contains(atom.low.as_str()) || protected.contains(&atom.low) {
                continue;
            }
            let Some(target) = index.short_names.get(&atom.low) else { continue };
            if s[a + 1..b].iter().all(|c| is_lower(*c)) && !in_path(&s, a, b) && (a == 0 || s[a - 1] != '-') && s.get(b) != Some(&'-') {
                take(i, i + 1, Some(target), &mut used, &mut edits);
            }
        }
    }
    if !index.fuzzy.is_empty() {
        let mut found: Vec<(f64, usize, usize, usize, Arc<Term>)> = Vec::new();
        for i in 0..n {
            if used[i] {
                continue;
            }
            for (j, key) in spans(i, &used) {
                if key.len() < 4 || !may_be_mangled(&atoms[i..j]) {
                    continue;
                }
                let onset = phon.pair(&key[..4]).0.first().copied();
                let Some(candidates) = index.fuzzy.get(&onset) else { continue };
                // einmal je Textfenster, nicht je Kandidat
                let key_phon = phon.pair(&key);
                let d = digits_of(i, j);
                for x in candidates {
                    let Some(score) = fuzzy_score(&atoms[i..j], &key, &key_phon, &d, x, &mut phon) else { continue };
                    if splits_compound(&s, &ranges, i, j, x) || in_path(&s, atoms[i].range.start, atoms[j - 1].range.end) {
                        continue;
                    }
                    found.push((-score, j - i, i, j, x.clone()));
                }
            }
        }
        // beste Punktzahl zuerst, bei Gleichstand das kürzere Fenster (Python-Tupelordnung)
        found.sort_by(|l, r| {
            l.0.partial_cmp(&r.0)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then(l.1.cmp(&r.1))
                .then(l.2.cmp(&r.2))
                .then(l.3.cmp(&r.3))
                // Ein aktueller Beleg entscheidet nur bei gleicher Punktzahl und gleichem Fenster.
                .then(r.4.from_screen.cmp(&l.4.from_screen))
                .then_with(|| l.4.term_scalars.cmp(&r.4.term_scalars))
        });
        for (_, _, i, j, x) in &found {
            if used[*i..*j].iter().any(|u| *u) {
                continue;
            }
            take(*i, *j, Some(x), &mut used, &mut edits);
        }
    }
    if edits.is_empty() {
        return unchanged();
    }
    edits.sort_by(|l, r| l.0.cmp(&r.0).then(l.1.cmp(&r.1)).then_with(|| l.2.chars().cmp(r.2.chars())));
    let mut snapped: Vec<String> = Vec::new();
    for e in &edits {
        if !snapped.contains(&e.2) {
            snapped.push(e.2.clone());
        }
    }
    let mut out = s.clone();
    for (a, b, term) in edits.iter().rev() {
        out.splice(*a..*b, term.chars());
    }
    SnapResult { text: chars_to_string(&out), snapped }
}

// MARK: Regeln

fn exact_ok(w: &[Atom], x: &Term, gaps: &[String]) -> bool {
    if w.len() == 1 {
        return x.casing && !x.label && !common_words().contains(w[0].low.as_str());
    }
    if !x.distinctive {
        return false; // getrennte Schreibung schlichter Namen läuft über die Fuzzy-Regeln
    }
    if w.iter().all(|a| function_words().contains(a.low.as_str())) {
        return false;
    }
    // „check in der Pause“ ist kein „Check-In“; mit Bindestrich oder als Teil des Begriffs („North Star Studio“) schon
    for (k, a) in w.iter().enumerate() {
        if function_words().contains(a.low.as_str()) && !x.own_words.contains(&a.low) {
            let lo = k.saturating_sub(1);
            let hi = (k + 1).min(gaps.len());
            if !(lo < hi && gaps[lo..hi].iter().any(|g| g == "-")) {
                return false;
            }
        }
    }
    true
}

fn may_be_mangled(w: &[Atom]) -> bool {
    if w.len() == 1 {
        return w[0].upper_start && !common_words().contains(w[0].low.as_str());
    }
    !function_words().contains(w[0].low.as_str()) && !function_words().contains(w[w.len() - 1].low.as_str())
}

/// Maximale theoretische `SequenceMatcher::ratio()` zweier Folgen: `2 * min(len_a, len_b) / (len_a + len_b)`.
/// Beweis: die Summe der passenden Blöcke ist höchstens `min(len_a, len_b)`, und `ratio = 2 * m / (len_a + len_b)`.
fn ratio_upper_bound(a: usize, b: usize) -> f64 {
    let total = a + b;
    if total == 0 { 1.0 } else { 2.0 * a.min(b) as f64 / total as f64 }
}

fn phon_upper_bound(a: &PhonKey, b: &PhonKey) -> f64 {
    ratio_upper_bound(a.0.len(), b.0.len()).max(ratio_upper_bound(a.1.len(), b.1.len()))
}

fn fuzzy_score(w: &[Atom], key: &[char], kp: &PhonKey, digits: &[String], x: &Term, phon: &mut PhonCache) -> Option<f64> {
    let ratio = key.len() as f64 / x.key.len() as f64;
    if !(LEN_MIN..=LEN_MAX).contains(&ratio) {
        return None;
    }
    if digits != x.digits.as_slice() {
        return None; // „Gemma 3“ ist nie „Gemma 4“
    }
    let need;
    if w.len() == 1 {
        if !w[0].upper_start || common_words().contains(w[0].low.as_str()) {
            return None;
        }
        need = PHON_NEED;
    } else {
        if w.iter().any(|a| function_words().contains(a.low.as_str()) && !x.own_words.contains(&a.low)) {
            return None;
        }
        if w[0].upper_start {
            need = PHON_NEED;
        } else if x.distinctive {
            need = PHON_TIGHT;
        } else {
            return None;
        }
    }
    if kp.0.first() != x.phon_key.0.first() {
        return None; // „Brain“ ist nicht „GBrain“
    }
    // Verlustfreier Vorfilter: liegt schon die theoretische Obergrenze strikt unter dem Schwellwert, kann
    // SequenceMatcher ihn nie erreichen. Gleichstand (`==`) wird gerechnet, nicht verworfen.
    if ratio_upper_bound(key.len(), x.key.len()) < SPELL_NEED || phon_upper_bound(kp, &x.phon_key) < need {
        return None;
    }
    let spell = SequenceMatcher::new(key, &x.key).ratio();
    if spell < SPELL_NEED {
        return None;
    }
    let Some(sim) = phon_sim_at_least(kp, &x.phon_key, need) else {
        return None;
    };
    if kp.0 != x.phon_key.0 {
        // kein echtes Homophon:
        if contains(&x.key, key) || contains(key, &x.key) {
            return None; // Wort oder Endung mehr/weniger
        }
        let m = key.len().min(x.key.len());
        let mut common = m;
        for p in 0..m {
            if key[p] != x.key[p] {
                common = p;
                break;
            }
        }
        if common + INFLECTION_TAIL >= m {
            return None; // „Trainingsplatz“ / „Trainingsplan“
        }
    }
    if w.len() == x.parts.len() && x.parts.len() > 1 {
        for (a, p) in w.iter().zip(x.parts.iter()) {
            if !word_matches(&a.low_scalars, p, phon) {
                return None;
            }
        }
    }
    Some(sim + spell)
}

/// Ein Wort einer mehrteiligen Marke: „Whisper“ ~ „Wispr“, aber „Mode“ ist nicht „Code“
fn word_matches(spoken: &[char], part: &[char], phon: &mut PhonCache) -> bool {
    let sp = phon.pair(spoken);
    let pp = phon.pair(part);
    if sp.0 == pp.0 || sp.1 == pp.1 {
        return true;
    }
    spoken.len().min(part.len()) >= 5 && sp.0.first() == pp.0.first() && phon_sim_at_least(&sp, &pp, 0.8).is_some()
}

/// Wie `phon_sim` (Maximum beider Lautschlüssel-Ratios), aber mit sicherem Längenvorfilter: Folgen, deren Obergrenze
/// strikt unter `need` liegt, werden nicht mit `SequenceMatcher` verglichen. Gibt `None` zurück, wenn `phon_sim < need`.
fn phon_sim_at_least(a: &PhonKey, b: &PhonKey, need: f64) -> Option<f64> {
    let upper0 = ratio_upper_bound(a.0.len(), b.0.len());
    let upper1 = ratio_upper_bound(a.1.len(), b.1.len());
    if upper0.max(upper1) < need {
        return None;
    }
    let x = if upper0 < need { f64::NEG_INFINITY } else { SequenceMatcher::new(&a.0, &b.0).ratio() };
    let y = if upper1 < need { f64::NEG_INFINITY } else { SequenceMatcher::new(&a.1, &b.1).ratio() };
    let sim = x.max(y);
    (sim >= need).then_some(sim)
}

/// Teil einer URL, Mailadresse, eines Pfads, Flags oder Bezeichners: wird nie umgeschrieben
fn in_path(s: &[char], start: usize, end: usize) -> bool {
    let before = if start > 0 { Some(s[start - 1]) } else { None };
    if let Some(b) = before {
        if "./\\@_~#$=".contains(b) {
            return true;
        }
    }
    if before == Some('-') {
        let lo = start.saturating_sub(2);
        let hi = start - 1;
        if !(lo < hi && is_alnum_slice(&s[lo..hi])) {
            return true; // „--flag“
        }
    }
    let a1 = s.get(end).copied();
    let a2 = s.get(end + 1).copied();
    if a1 == Some('.') {
        if let Some(a2) = a2 {
            if is_alnum(a2) {
                return true;
            }
        }
    }
    if let (Some(a1), Some(a2)) = (a1, a2) {
        if "/\\@_".contains(a1) && !is_space(a2) {
            return true;
        }
    }
    false
}

/// Ein Begriff mit Leerzeichen darf eine längere Bindestrich-Zusammensetzung nicht zerreißen („Claude-Code-Session“)
fn splits_compound(s: &[char], atoms: &[Range<usize>], i: usize, j: usize, x: &Term) -> bool {
    if !x.term_scalars.contains(&' ') {
        return false;
    }
    let mut hyphen = false;
    for k in i..i.max(j.saturating_sub(1)) {
        if atoms[k + 1].start - atoms[k].end == 1 && s[atoms[k].end] == '-' {
            hyphen = true;
            break;
        }
    }
    if !hyphen {
        return false;
    }
    let a = atoms[i].start;
    let b = atoms[j - 1].end;
    (a > 0 && s[a - 1] == '-') || (b < s.len() && s[b] == '-')
}

/// Buchstabierte Wörter („H-E-R-D-R“): drei oder mehr Einzelbuchstaben hintereinander bleiben, wie gesprochen
fn spelled_out(s: &[char], atoms: &[Range<usize>], joined: &[bool]) -> Vec<bool> {
    let mut out = vec![false; atoms.len()];
    let mut run: Vec<usize> = Vec::new();
    for (k, a) in atoms.iter().enumerate() {
        if a.len() == 1 && is_alpha(s[a.start]) {
            run.push(k);
            if joined[k] {
                continue;
            }
        }
        if run.len() >= 3 {
            for m in &run {
                out[*m] = true;
            }
        }
        run.clear();
    }
    out
}

// MARK: Zerlegung

/// `_ATOM = [^\W\d_]*\d+(?:\.\d+)+|[^\W_]+` (Versionsnummern bleiben ein Atom)
fn atoms_of(s: &[char]) -> Vec<Range<usize>> {
    let mut out = Vec::new();
    let n = s.len();
    let mut p = 0;
    while p < n {
        // Alternative 1: Buchstaben* Ziffern+ (\.Ziffern+)+
        let mut q = p;
        while q < n && is_letterish(s[q]) {
            q += 1;
        }
        let mut d = q;
        while d < n && is_decimal(s[d]) {
            d += 1;
        }
        if d > q {
            let mut e = d;
            let mut groups = 0;
            while e + 1 < n && s[e] == '.' && is_decimal(s[e + 1]) {
                e += 1;
                while e < n && is_decimal(s[e]) {
                    e += 1;
                }
                groups += 1;
            }
            if groups > 0 {
                out.push(p..e);
                p = e;
                continue;
            }
        }
        // Alternative 2: Wortzeichen ohne Unterstrich
        let mut r = p;
        while r < n && is_alnum(s[r]) {
            r += 1;
        }
        if r > p {
            out.push(p..r);
            p = r;
        } else {
            p += 1;
        }
    }
    out
}

/// `_GAP.fullmatch`: nur Leerzeichen/Tab/NBSP oder genau ein Bindestrich
fn is_gap(g: &[char]) -> bool {
    if g.len() == 1 && g[0] == '-' {
        return true;
    }
    !g.is_empty() && g.iter().all(|c| *c == ' ' || *c == '\t' || *c == '\u{a0}')
}

/// `_TERM_CHARS.fullmatch`: Wortzeichenfolgen, getrennt durch genau ein Leerzeichen, einen Punkt oder Bindestrich
fn is_term_shaped(s: &[char]) -> bool {
    if s.is_empty() {
        return false;
    }
    let mut expect_word = true;
    for &c in s {
        if is_alnum(c) {
            expect_word = false;
            continue;
        }
        if expect_word {
            return false;
        }
        if c != ' ' && c != '.' && c != '-' {
            return false;
        }
        expect_word = true;
    }
    !expect_word
}

/// `_collapse(parts)`: casefold, nur Wortzeichen ohne Unterstrich
fn collapse(parts: &[&str]) -> Scalars {
    casefold(&parts.join(" ")).chars().filter(|c| is_alnum(*c)).collect()
}

fn split_space_hyphen(s: &[char]) -> Vec<Scalars> {
    let mut out: Vec<Scalars> = Vec::new();
    let mut cur: Scalars = Vec::new();
    let mut saw_sep = false;
    for &c in s {
        if is_space(c) || c == '-' {
            saw_sep = true;
            continue;
        }
        if saw_sep {
            out.push(std::mem::take(&mut cur));
            saw_sep = false;
        }
        cur.push(c);
    }
    if saw_sep {
        cur.clear();
    }
    out.push(cur);
    out
}

const UPPER_SET: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÜ";
const LOWER_SET: &str = "abcdefghijklmnopqrstuvwxyzäöüß";

/// `re.findall(r"[A-ZÄÖÜ]+(?![a-zäöüß])|[A-ZÄÖÜ]?[a-zäöüß]+|\d+", w)`
fn term_parts(w: &[char]) -> Vec<String> {
    let mut out = Vec::new();
    let n = w.len();
    let u = |i: usize| i < n && UPPER_SET.contains(w[i]);
    let l = |i: usize| i < n && LOWER_SET.contains(w[i]);
    let mut p = 0;
    while p < n {
        let mut q = p;
        while u(q) {
            q += 1;
        }
        if q > p {
            if !l(q) {
                out.push(chars_to_string(&w[p..q]));
                p = q;
                continue;
            }
            if q - 1 > p {
                out.push(chars_to_string(&w[p..q - 1]));
                p = q - 1;
                continue;
            }
        }
        let mut r = p;
        if u(r) && l(r + 1) {
            r += 1;
        }
        if l(r) {
            while l(r) {
                r += 1;
            }
            out.push(chars_to_string(&w[p..r]));
            p = r;
            continue;
        }
        let mut d = p;
        while d < n && is_decimal(w[d]) {
            d += 1;
        }
        if d > p {
            out.push(chars_to_string(&w[p..d]));
            p = d;
            continue;
        }
        p += 1;
    }
    out
}

/// `[a-zäöüß][A-ZÄÖÜ]|[A-ZÄÖÜ]{2,}[a-zäöüß]{2,}|^[A-ZÄÖÜ]{2}[a-zäöüß]`
fn is_camel(s: &[char]) -> bool {
    let n = s.len();
    let u = |i: usize| i < n && UPPER_SET.contains(s[i]);
    let l = |i: usize| i < n && LOWER_SET.contains(s[i]);
    if u(0) && u(1) && l(2) {
        return true;
    }
    for i in 0..n {
        if l(i) && u(i + 1) {
            return true;
        }
        if u(i) && u(i + 1) && l(i + 2) && l(i + 3) {
            return true;
        }
    }
    false
}

fn contains(hay: &[char], needle: &[char]) -> bool {
    if needle.len() > hay.len() {
        return false;
    }
    if needle.is_empty() {
        return true;
    }
    hay.windows(needle.len()).any(|w| w == needle)
}

// MARK: Phonetik

/// Grober deutscher Lautschlüssel (`glossary_learn.phon`): was gleich klingt, wird gleich (v/f/w, c/k/z/s, ei/ai …)
pub fn phon(input: &str) -> String {
    let s: Scalars = casefold(input).chars().collect();
    chars_to_string(&phon_scalars(&s))
}

const PHON_RULES: [(&str, &str); 17] = [
    ("sch", "s"),
    ("ph", "f"),
    ("th", "t"),
    ("ck", "k"),
    ("qu", "kw"),
    ("ai", "ei"),
    ("ey", "ei"),
    ("ay", "ei"),
    ("ie", "i"),
    ("y", "i"),
    ("w", "v"),
    ("v", "f"),
    ("z", "s"),
    ("ß", "s"),
    ("x", "ks"),
    ("dt", "t"),
    ("h", ""),
];

/// `str.replace` nacheinander, dann c→s vor e/i/j, sonst c→k, dann Doppelte zusammenziehen (`(.)\1+`)
fn phon_scalars(input: &[char]) -> Scalars {
    let mut s: Scalars = input.to_vec();
    for (from, to) in PHON_RULES {
        let from: Scalars = from.chars().collect();
        let to: Scalars = to.chars().collect();
        if s.len() < from.len() {
            continue;
        }
        let mut out: Scalars = Vec::with_capacity(s.len());
        let mut i = 0;
        let n = s.len();
        let m = from.len();
        let mut hit = false;
        while i < n {
            if i + m <= n && s[i..i + m] == from[..] {
                out.extend_from_slice(&to);
                i += m;
                hit = true;
            } else {
                out.push(s[i]);
                i += 1;
            }
        }
        if hit {
            s = out;
        }
    }
    for i in 0..s.len() {
        if s[i] == 'c' {
            let next = s.get(i + 1).copied();
            s[i] = if matches!(next, Some('e') | Some('i') | Some('j')) { 's' } else { 'k' };
        }
    }
    let mut out: Scalars = Vec::with_capacity(s.len());
    for c in s {
        if out.last() != Some(&c) || c == '\n' {
            out.push(c);
        }
    }
    out
}

/// Deutsches „er“ vor Konsonant klingt wie „a“ („Superbase“ = „Supabase“), nicht in der ersten Silbe („ver-“)
fn vocalise_r(s: &[char]) -> Scalars {
    if s.len() < 5 {
        return s.to_vec();
    }
    let mut out = Vec::with_capacity(s.len());
    let mut i = 0;
    while i < s.len() {
        if i >= 3
            && i + 1 < s.len()
            && s[i] == 'e'
            && s[i + 1] == 'r'
            && is_word(s[i - 1])
            && is_word(s[i - 2])
            && is_word(s[i - 3])
            && (i + 2 == s.len() || !"aeiouäöüy".contains(s[i + 2]))
        {
            out.push('a');
            i += 2;
            continue;
        }
        out.push(s[i]);
        i += 1;
    }
    out
}

/// (Lautschlüssel, Lautschlüssel mit vokalisiertem r) – `_phon_pair`
pub(crate) fn phon_pair(s: &[char]) -> PhonKey {
    let fold = |x: &[char]| -> Scalars {
        if x.iter().all(|c| c.is_ascii() && !is_upper(*c)) {
            x.to_vec()
        } else {
            casefold(&chars_to_string(x)).chars().collect()
        }
    };
    (phon_scalars(&fold(s)), phon_scalars(&fold(&vocalise_r(s))))
}

/// Lautschlüssel zwischengespeichert (wie `functools.lru_cache` im Original)
#[derive(Default)]
pub(crate) struct PhonCache {
    map: HashMap<Scalars, PhonKey>,
}

impl PhonCache {
    fn pair(&mut self, s: &[char]) -> PhonKey {
        if let Some(p) = self.map.get(s) {
            return p.clone();
        }
        let p = phon_pair(s);
        self.map.insert(s.to_vec(), p.clone());
        p
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn terms(t: &[&str]) -> Vec<String> {
        t.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn snaps_exact_and_fuzzy() {
        let t = terms(&["Supabase", "LinearApp", "GitHub"]);
        assert_eq!(snap("läuft auf Superbase", &t, &[]).text, "läuft auf Supabase");
        assert_eq!(snap("die linear app läuft", &t, &[]).text, "die LinearApp läuft");
        assert_eq!(snap("auf github", &t, &[]).snapped, vec!["GitHub".to_string()]);
    }

    #[test]
    fn phon_rules() {
        assert_eq!(phon("Schule"), "sule");
        assert_eq!(phon("Whisper"), phon("Wisper"));
    }

    fn glossary_400() -> Vec<String> {
        let mut terms: Vec<String> = [
            "Supabase", "LinearApp", "GitHub", "SuperWispr", "Claude Code", "North Star Studio", "Kubernetes", "PostgreSQL",
            "TypeScript", "Docker Compose", "Nextcloud", "Notion", "Obsidian", "FastAPI", "GraphQL", "Webhooks", "Projekt Süd",
            "Projekt Nord", "Mitarbeiter", "Sicherheit", "Synchronisation", "Verschlüsselung", "Wiederherstellung", "Aufnahme",
            "Erkennung", "Glossar", "Snippets", "Protokoll", "Rückerstattung", "Quartalsbudget", "Meilenstein", "Kundenvertrag",
            "Vertriebsleiter", "Entwicklerteam", "Werkzeugkasten", "Sitzungsprotokoll", "Zahlungsziel", "Angebotsvorlage",
            "Rechnungsnummer", "Lieferantenliste",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        let stems = [
            "Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa", "Lambda", "Mu", "Nu", "Xi",
            "Omicron", "Pi", "Rho", "Sigma", "Tau", "Upsilon",
        ];
        while terms.len() < 400 {
            let i = terms.len();
            terms.push(format!("{}{}", stems[i % stems.len()], i));
        }
        terms
    }

    /// Alte, ungefilterte Bewertung als Referenz für die Parität (ohne Längenvorfilter und ohne geteilten Fenster-Phonkey)
    fn fuzzy_score_reference(w: &[Atom], key: &[char], digits: &[String], x: &Term, phon: &mut PhonCache) -> Option<f64> {
        let ratio = key.len() as f64 / x.key.len() as f64;
        if !(LEN_MIN..=LEN_MAX).contains(&ratio) {
            return None;
        }
        if digits != x.digits.as_slice() {
            return None;
        }
        let need;
        if w.len() == 1 {
            if !w[0].upper_start || common_words().contains(w[0].low.as_str()) {
                return None;
            }
            need = PHON_NEED;
        } else {
            if w.iter().any(|a| function_words().contains(a.low.as_str()) && !x.own_words.contains(&a.low)) {
                return None;
            }
            if w[0].upper_start {
                need = PHON_NEED;
            } else if x.distinctive {
                need = PHON_TIGHT;
            } else {
                return None;
            }
        }
        let kp = phon.pair(key);
        if kp.0.first() != x.phon_key.0.first() {
            return None;
        }
        let spell = SequenceMatcher::new(key, &x.key).ratio();
        if spell < SPELL_NEED {
            return None;
        }
        let sim = SequenceMatcher::new(&kp.0, &x.phon_key.0).ratio().max(SequenceMatcher::new(&kp.1, &x.phon_key.1).ratio());
        if sim < need {
            return None;
        }
        if kp.0 != x.phon_key.0 {
            if contains(&x.key, key) || contains(key, &x.key) {
                return None;
            }
            let m = key.len().min(x.key.len());
            let mut common = m;
            for p in 0..m {
                if key[p] != x.key[p] {
                    common = p;
                    break;
                }
            }
            if common + INFLECTION_TAIL >= m {
                return None;
            }
        }
        if w.len() == x.parts.len() && x.parts.len() > 1 {
            for (a, p) in w.iter().zip(x.parts.iter()) {
                let sp = phon.pair(&a.low_scalars);
                let pp = phon.pair(p);
                let same = sp.0 == pp.0
                    || sp.1 == pp.1
                    || (a.low_scalars.len().min(p.len()) >= 5
                        && sp.0.first() == pp.0.first()
                        && SequenceMatcher::new(&sp.0, &pp.0).ratio().max(SequenceMatcher::new(&sp.1, &pp.1).ratio()) >= 0.8);
                if !same {
                    return None;
                }
            }
        }
        Some(sim + spell)
    }

    #[test]
    fn prefilter_upper_bound_holds_for_400_term_glossary() {
        let terms = glossary_400();
        let index = build_index(&terms, &HashSet::new(), &[]);
        let all: Vec<&Arc<Term>> = index.exact.values().collect();
        assert_eq!(all.len(), 400);
        for (i, x) in all.iter().enumerate().step_by(5) {
            for y in all.iter().skip(i).step_by(7) {
                let char_bound = ratio_upper_bound(x.key.len(), y.key.len());
                let actual_spell = SequenceMatcher::new(&x.key, &y.key).ratio();
                assert!(actual_spell <= char_bound + 1e-12, "Zeichen-Obergrenze verletzt");
                if char_bound < SPELL_NEED {
                    assert!(actual_spell < SPELL_NEED, "Vorfilter würde einen gültigen Treffer verlieren");
                }
                let phon_bound = phon_upper_bound(&x.phon_key, &y.phon_key);
                let actual_phon = SequenceMatcher::new(&x.phon_key.0, &y.phon_key.0)
                    .ratio()
                    .max(SequenceMatcher::new(&x.phon_key.1, &y.phon_key.1).ratio());
                assert!(actual_phon <= phon_bound + 1e-12, "Phonem-Obergrenze verletzt");
                for need in [PHON_NEED, PHON_TIGHT] {
                    if phon_bound < need {
                        assert!(actual_phon < need);
                    }
                }
            }
        }
    }

    #[test]
    fn prefilter_and_window_phon_cache_match_reference_on_400_term_glossary() {
        let terms = glossary_400();
        let screen: HashSet<&str> = HashSet::new();
        let index = build_index(&terms, &screen, &[]);
        let probe = "läuft auf Superbase und linear app mit github, kubernetis, postgresql, quartalsbudget und projet süd für das ganze team";
        let s: Scalars = probe.chars().collect();
        let ranges = atoms_of(&s);
        let atoms: Vec<Atom> = ranges
            .iter()
            .map(|r| {
                let slice = &s[r.clone()];
                let low = casefold(&chars_to_string(slice));
                let low_scalars: Scalars = low.chars().collect();
                Atom {
                    range: r.clone(),
                    key: low_scalars.iter().copied().filter(|c| is_alnum(*c)).collect(),
                    low_scalars,
                    low,
                    digits: digit_runs(slice),
                    upper_start: is_upper(s[r.start]),
                }
            })
            .collect();
        let n = atoms.len();
        let mut joined = vec![false; n];
        for k in 0..n.saturating_sub(1) {
            joined[k] = is_gap(&s[atoms[k].range.end..atoms[k + 1].range.start]);
        }
        let mut phon_prod = PhonCache::default();
        let mut phon_ref = PhonCache::default();
        let mut compared = 0usize;
        for i in 0..n {
            let mut key: Scalars = Vec::new();
            for j in i..(n.min(i + index.window)) {
                if j > i && !joined[j - 1] {
                    break;
                }
                key.extend_from_slice(&atoms[j].key);
                if key.len() < 4 || !may_be_mangled(&atoms[i..=j]) {
                    continue;
                }
                let key_phon = phon_prod.pair(&key);
                let onset = key_phon.0.first().copied();
                let Some(candidates) = index.fuzzy.get(&onset) else { continue };
                let digits: Vec<String> = atoms[i..=j].iter().flat_map(|a| a.digits.iter().cloned()).collect();
                for x in candidates {
                    let got = fuzzy_score(&atoms[i..=j], &key, &key_phon, &digits, x, &mut phon_prod);
                    let want = fuzzy_score_reference(&atoms[i..=j], &key, &digits, x, &mut phon_ref);
                    assert_eq!(got, want, "Abweichung für Fenster „{}“ und Begriff „{}“", chars_to_string(&key), x.term);
                    compared += 1;
                }
            }
        }
        assert!(compared >= 300, "zu wenige Kandidatenvergleiche: {compared}");
        let results: Vec<SnapResult> = (0..3).map(|_| snap(probe, &terms, &[])).collect();
        assert_eq!(results[0].text, results[1].text);
        assert_eq!(results[1].text, results[2].text);
        assert!(results[0].text.contains("Supabase"));
        assert!(results[0].text.contains("LinearApp"));
        assert!(results[0].text.contains("GitHub"));
        assert!(results[0].snapped.iter().any(|t| t == "Supabase"));
    }
}
