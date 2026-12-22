//! Nachbearbeitung in purem Rust (kein Netz, kein Modell): Aliase, Zögerlaute, Stotter-Schleifen,
//! Kontext-Disambiguierung, Begriffs-Snapping. 1:1-Port von `LocalPostprocess.swift`. Deterministisch und schnell;
//! alles andere bleibt Zeichen für Zeichen stehen.

use crate::context;
use crate::glossary::valid_term;
use crate::term_snapper;
use crate::text_kit::*;
use fancy_regex::Regex;
use std::collections::{BTreeMap, HashSet};
use std::sync::{Arc, Mutex, OnceLock};

const SENTENCE_END: [char; 4] = ['.', '!', '?', '…'];
const SOFT_PUNCT: [char; 3] = [',', ';', ':'];

fn is_sentence_end(c: char) -> bool {
    SENTENCE_END.contains(&c)
}

fn is_soft_punct(c: char) -> bool {
    SOFT_PUNCT.contains(&c)
}

/// Swift `Character.isLetter` (Skalar-Näherung)
fn is_letter(c: char) -> bool {
    is_alpha(c)
}

fn is_number_char(c: char) -> bool {
    is_numeric(c)
}

// MARK: Zögerlaute

/// ähm, äh, öhm, öh, ehm, uhm, mhm, hm(m) samt gedehnter Formen; Satzzeichen direkt dahinter gehören zum Treffer.
/// Nicht als Teil eines Worts, Pfads oder einer Adresse. Bewusst ohne „um“, „eh“, „er“ (deutsche Wörter).
fn filler_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| {
        Regex::new(
            r#"(?i)(?<![\p{L}\p{N}_/\\@'’-])(?<!\p{L}\.)(?:ä+h+m*|ö+h+m*|ehm+|uhm+|umm+|mhm+|h+mm*)(?![\p{L}\p{N}_/\\@'’-]|\.[\p{L}\p{N}])([ \t]*(?:[,;:.!?…]+))?"#,
        )
        .expect("Füllwort-Muster")
    })
}

/// Zögerlaute raus, dann Leerraum aufräumen wie früher der Daemon (`strip_fillers`): doppelte Leerzeichen der Erkennung zu
/// einem, kein Leerzeichen vor Satzzeichen, kein verwaistes „. “ am Anfang. Absätze (`\n\n`) und „.NET“ bleiben erhalten.
pub fn strip_fillers(text: &str) -> String {
    trim_leading_punctuation(&tidy_spaces(&remove_fillers(text)))
}

/// Läufe aus Leerzeichen/Tabs → ein Leerzeichen; Leerzeichen vor `, . ! ?` weg, wenn danach Leerraum oder Ende kommt
pub(crate) fn tidy_spaces(text: &str) -> String {
    let mut dirty = false;
    let mut prev_space = false;
    for b in text.bytes() {
        let space = b == 0x20 || b == 0x09;
        if prev_space && (space || b == 0x2C || b == 0x2E || b == 0x21 || b == 0x3F) {
            dirty = true;
            break;
        }
        prev_space = space;
    }
    if !dirty {
        return text.to_string();
    }
    let u: Vec<char> = text.chars().collect();
    let hspace = |c: char| c == ' ' || c == '\t';
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < u.len() {
        let c = u[i];
        if hspace(c) {
            let mut j = i;
            while j < u.len() && hspace(u[j]) {
                j += 1;
            }
            let next = u.get(j).copied();
            let after_next = u.get(j + 1).copied();
            if let Some(n) = next {
                if ",.!?".contains(n) && after_next.map(|a| is_space(a) || ",.!?…".contains(a)).unwrap_or(true) && !out.is_empty() {
                    i = j; // „Hallo .“ → „Hallo.“, aber „mit .NET“ bleibt
                    continue;
                }
            }
            if j - i >= 2 {
                out.push(' ');
            } else {
                out.push(c);
            }
            i = j;
            continue;
        }
        out.push(c);
        i += 1;
    }
    out
}

fn remove_fillers(text: &str) -> String {
    let re = filler_regex();
    let matches: Vec<fancy_regex::Captures<'_>> = re
        .captures_iter(text)
        .flatten()
        .filter(|c| {
            let m = c.get(0).expect("Gruppe 0");
            let word: String = m.as_str().chars().take_while(|c| is_letter(*c)).collect();
            if word.to_lowercase() == "hm" {
                let before = trim_horizontal(&text[..m.start()]);
                if before.chars().next_back().map(is_number_char).unwrap_or(false) {
                    return false; // „500 hm“ sind Höhenmeter
                }
            }
            !(word.chars().count() > 1 && word.chars().all(is_upper)) // „HM“ ist eine Abkürzung, kein Zögern
        })
        .collect();
    if matches.is_empty() {
        return text.to_string();
    }

    let mut out = String::new();
    let mut cursor = 0usize;
    // Ein entfernter, großgeschriebener Zögerlaut stand am Satzanfang: nächstes Wort groß
    let mut capitalize_next = false;

    fn append(out: &mut String, capitalize_next: &mut bool, piece: &str) {
        if *capitalize_next {
            if let Some((first, ch)) = piece.char_indices().find(|(_, c)| !c.is_whitespace()) {
                *capitalize_next = false;
                let word: Vec<char> = piece[first..].chars().take_while(|c| is_letter(*c)).collect();
                // „iPhone“, „macOS“ bleiben, wie sie sind
                if !word.is_empty() && word.iter().all(|c| is_lower(*c)) {
                    out.push_str(&piece[..first]);
                    out.extend(ch.to_uppercase());
                    out.push_str(&piece[first + ch.len_utf8()..]);
                    return;
                }
            }
        }
        out.push_str(piece);
    }

    for m in &matches {
        let whole = m.get(0).expect("Gruppe 0");
        if whole.start() > cursor {
            append(&mut out, &mut capitalize_next, &text[cursor..whole.start()]);
        }
        cursor = cursor.max(whole.end());
        let punct = m.get(1).map(|g| g.as_str()).unwrap_or("");

        while matches!(out.chars().next_back(), Some(' ') | Some('\t')) {
            out.pop();
        }
        let sentence_start = out.chars().next_back().map(|c| is_sentence_end(c) || is_newline(c)).unwrap_or(true);
        let first = whole.as_str().chars().next().expect("Treffer nicht leer");
        if sentence_start && first.to_lowercase().next() != Some(first) {
            capitalize_next = true;
        }

        let closing: String = punct.chars().filter(|c| is_sentence_end(*c)).collect();
        if !closing.is_empty() && !sentence_start {
            // „Das war's, ähm.“ → „Das war's.“
            while let Some(l) = out.chars().next_back() {
                if is_soft_punct(l) || l == ' ' {
                    out.pop();
                } else {
                    break;
                }
            }
            if !out.chars().next_back().map(is_sentence_end).unwrap_or(false) {
                out.push_str(&closing);
            }
        }

        // Rest dahinter: Leerraum und verwaiste Kommas schlucken, dann genau ein Leerzeichen setzen
        while let Some(c) = text[cursor..].chars().next() {
            if c == ' ' || c == '\t' {
                cursor += 1;
                continue;
            }
            if sentence_start && (c == ',' || c == ';') {
                cursor += 1;
                continue;
            }
            break;
        }
        if cursor >= text.len() {
            while let Some(l) = out.chars().next_back() {
                if is_soft_punct(l) || l == ' ' {
                    out.pop();
                } else {
                    break;
                }
            }
            break;
        }
        let next = text[cursor..].chars().next().expect("nicht am Ende");
        // Swift sieht hier ein `Character` (Graphem): „.“ + Kombinationszeichen ist kein Satzzeichen mehr
        let extended = text[cursor + next.len_utf8()..].chars().next().map(|c| is_mark(c) || c == '\u{200D}' || c == '\u{200C}').unwrap_or(false);
        if !extended && (is_sentence_end(next) || is_soft_punct(next)) {
            // „Das war's, ähm .“ → kein Komma vor dem Satzzeichen
            while let Some(l) = out.chars().next_back() {
                if is_soft_punct(l) {
                    out.pop();
                } else {
                    break;
                }
            }
        } else if let Some(l) = out.chars().next_back() {
            if !is_newline(l) && !"([{„\"".contains(l) && !is_newline(next) {
                out.push(' ');
            }
        }
    }
    if cursor < text.len() {
        append(&mut out, &mut capitalize_next, &text[cursor..]);
    }
    trim_whitespace_newlines(&out).to_string()
}

/// Verwaiste Satzzeichen am Anfang („. Warte“, „, und dann“) aus der Erkennung weg; „.NET“ und „…“ vor einem Wort bleiben
pub(crate) fn trim_leading_punctuation(text: &str) -> String {
    let rest = text.trim_start_matches(['.', ',']);
    if rest.len() == text.len() {
        return text.to_string();
    }
    match rest.chars().next() {
        Some(' ') | Some('\t') => rest.trim_start_matches([' ', '\t']).to_string(),
        _ => text.to_string(),
    }
}

// MARK: Glossar-Schnappschuss und Aliase

/// `key(_:)`: klein, einfache Leerzeichen
fn key(s: &str) -> String {
    s.to_lowercase().split(|c: char| c.is_whitespace()).filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" ")
}

struct Compiled {
    terms: Vec<String>,
    aliases: BTreeMap<String, String>,
    regex: Arc<Regex>,
    table: Arc<BTreeMap<String, String>>,
}

fn pattern_cache() -> &'static Mutex<Vec<Compiled>> {
    static C: OnceLock<Mutex<Vec<Compiled>>> = OnceLock::new();
    C.get_or_init(|| Mutex::new(Vec::new()))
}

/// Übersetzt Glossar → ein Muster nur einmal je Glossar (das Glossar ändert sich selten, Diktate sind häufig)
fn compiled(terms: &[String], aliases: &BTreeMap<String, String>) -> Option<(Arc<Regex>, Arc<BTreeMap<String, String>>)> {
    let mut cache = pattern_cache().lock().ok()?;
    if let Some(hit) = cache.iter().find(|c| c.terms == terms && &c.aliases == aliases) {
        return Some((hit.regex.clone(), hit.table.clone()));
    }
    let mut table: BTreeMap<String, String> = BTreeMap::new();
    for t in terms {
        if !key(t).is_empty() {
            table.insert(key(t), t.clone());
        }
    }
    for (heard, canonical) in aliases {
        if !key(heard).is_empty() {
            table.insert(key(heard), canonical.clone());
        }
    }
    if table.is_empty() {
        return None;
    }
    let mut keys: Vec<&String> = table.keys().collect();
    keys.sort_by(|a, b| {
        let (la, lb) = (a.chars().count(), b.chars().count());
        if la == lb {
            a.cmp(b)
        } else {
            lb.cmp(&la)
        }
    });
    let alternatives: Vec<String> = keys.iter().map(|k| regex::escape(k).replace(' ', r"[ \t]+")).collect();
    let pattern = format!(r"(?i)(?<![\p{{L}}\p{{M}}\p{{N}}_])(?:{})(?![\p{{L}}\p{{M}}\p{{N}}_])", alternatives.join("|"));
    let regex = Arc::new(Regex::new(&pattern).ok()?);
    let table = Arc::new(table);
    cache.push(Compiled { terms: terms.to_vec(), aliases: aliases.clone(), regex: regex.clone(), table: table.clone() });
    if cache.len() > 8 {
        cache.remove(0);
    }
    Some((regex, table))
}

/// Alias → Zielschreibweise und Begriff → exakte Schreibweise, ohne Groß/Klein, nur an Wortgrenzen, in einem Durchgang
/// (längster Treffer zuerst, keine Kettenersetzung). Pfade, URLs und Adressen bleiben unberührt.
pub fn snap_terms(text: &str, terms: &[String], aliases: &BTreeMap<String, String>) -> String {
    if text.is_empty() || (terms.is_empty() && aliases.is_empty()) {
        return text.to_string();
    }
    let Some((regex, table)) = compiled(terms, aliases) else { return text.to_string() };
    let mut out = String::with_capacity(text.len());
    let mut cursor = 0usize;
    for m in regex.find_iter(text).flatten() {
        let Some(canonical) = table.get(&key(m.as_str())) else { continue };
        if inside_address(text, m.start(), m.end()) {
            continue;
        }
        out.push_str(&text[cursor..m.start()]);
        out.push_str(canonical);
        cursor = m.end();
    }
    out.push_str(&text[cursor..]);
    out
}

/// Steckt der Treffer in einem größeren Pfad, einer URL, Adresse oder einem Dateinamen („github.com“, „a/b“)?
fn inside_address(text: &str, start: usize, end: usize) -> bool {
    let is_ws = is_whitespace_or_newline;
    let mut s = start;
    while let Some(c) = text[..s].chars().next_back() {
        if is_ws(c) {
            break;
        }
        s -= c.len_utf8();
    }
    let mut e = end;
    while let Some(c) = text[e..].chars().next() {
        if is_ws(c) {
            break;
        }
        e += c.len_utf8();
    }
    let token = text[s..e].trim_matches(|c| ".,;:!?…()[]{}\"'„“”‚‘’»«".contains(c));
    if token.to_lowercase() == text[start..end].to_lowercase() {
        return false;
    }
    if token.contains('/') || token.contains('@') || token.contains('\\') {
        return true;
    }
    static DOT: OnceLock<Regex> = OnceLock::new();
    DOT.get_or_init(|| Regex::new(r"[\p{L}\p{N}]\.[\p{L}\p{N}]").expect("Punkt-Muster")).is_match(token).unwrap_or(false)
}

/// Nur gelernte Aliase („gehört“ → Schreibweise), ohne Begriffs-Snapping
pub fn apply_aliases(text: &str, aliases: &BTreeMap<String, String>) -> String {
    snap_terms(text, &[], aliases)
}

// MARK: Stotter-Schleifen

/// Port von `postprocess.collapse_repetition_loops`: dasselbe Wort ≥ 4× direkt hintereinander (Groß/Klein und
/// `. , ! ? ; : …` dazwischen egal) → einmal, erste Schreibweise, dahinter das letzte Satzzeichen der Schleife. 2× und 3×
/// bleiben als Betonung. Nie: Ziffern, Zahlwörter null–neun (auch englisch), `---`, Bindestrich-, Pfad- und Code-Tokens.
fn loop_regex() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| {
        Regex::new(
            r#"(?i)(?<![^\s"'„“‚‘»«(\[])([\p{L}\p{Nl}\p{No}]+)(?:[.,!?;:…]*\s+(?:[.,!?;:…]+\s+)*\1(?=[.,!?;:…]*(?:[\s"'“”‘’»«)\]]|$))){3,}(?:\s+[.,!?;:…]+(?!\S)|[.,!?;:…])*"#,
        )
        .expect("Schleifen-Muster")
    })
}

fn loop_marks() -> &'static regex::Regex {
    static R: OnceLock<regex::Regex> = OnceLock::new();
    R.get_or_init(|| regex::Regex::new(r"[.,!?;:…]+").expect("Zeichen-Muster"))
}

fn number_words() -> &'static HashSet<&'static str> {
    static S: OnceLock<HashSet<&'static str>> = OnceLock::new();
    S.get_or_init(|| {
        "null eins zwei zwo drei vier fünf sechs sieben acht neun zero one two three four five six seven eight nine"
            .split(' ')
            .collect()
    })
}

/// Ergebnis: Text und Zahl der eingeklappten Schleifen
pub fn collapse_loops(text: &str) -> (String, usize) {
    if text.is_empty() {
        return (text.to_string(), 0);
    }
    let matches: Vec<fancy_regex::Captures<'_>> = loop_regex().captures_iter(text).flatten().collect();
    if matches.is_empty() {
        return (text.to_string(), 0);
    }
    let mut out = String::new();
    let mut cursor = 0usize;
    let mut count = 0usize;
    for m in &matches {
        let whole = m.get(0).expect("Gruppe 0");
        let word = m.get(1).map(|g| g.as_str()).unwrap_or("");
        let mut replacement = whole.as_str().to_string();
        if is_alpha_string(word) && !number_words().contains(casefold(word).as_str()) {
            count += 1;
            let marks = loop_marks().find_iter(whole.as_str()).last().map(|x| x.as_str()).unwrap_or("");
            replacement = format!("{word}{marks}");
        }
        out.push_str(&text[cursor..whole.start()]);
        out.push_str(&replacement);
        cursor = whole.end();
    }
    out.push_str(&text[cursor..]);
    (out, count)
}

// MARK: Ganzer Weg

/// Glossar-Begriffe plus höchstens 12 gültige, neue Bildschirm-Begriffe (wie `server.context_terms`).
/// Gibt (bekannte Begriffe, neue Bildschirm-Begriffe) zurück.
pub fn known_terms(glossary: &[String], screen: &[String]) -> (Vec<String>, Vec<String>) {
    let low: HashSet<String> = glossary.iter().map(|t| t.to_lowercase()).collect();
    let mut seen: HashSet<&str> = HashSet::new();
    let mut extra: Vec<String> = Vec::new();
    for t in screen {
        if !seen.insert(t.as_str()) {
            continue;
        }
        if !valid_term(t) || low.contains(&t.to_lowercase()) {
            continue;
        }
        extra.push(t.clone());
        if extra.len() == 12 {
            break;
        }
    }
    let mut known = glossary.to_vec();
    known.extend(extra.iter().cloned());
    (known, extra)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PostprocessResult {
    pub text: String,
    /// eingerastete Begriffe (Textreihenfolge, je einmal), inkl. Kontext-Disambiguierung
    pub snapped: Vec<String>,
    /// eingeklappte Stotter-Schleifen
    pub loops: usize,
}

/// Der ganze deterministische Weg, wie früher der Roh-Modus des Daemons: gelernte Aliase → Zögerlaute raus →
/// Stotter-Schleifen (ab 4×) → Kontext-Disambiguierung (Claude/Cloud …) → Begriffe einrasten (Glossar + Bildschirm).
pub fn run(text: &str, terms: &[String], aliases: &BTreeMap<String, String>, screen_terms: &[String]) -> PostprocessResult {
    let (known, screen) = known_terms(terms, screen_terms);
    let mut t = strip_fillers(&apply_aliases(text, aliases));
    let (collapsed, loops) = collapse_loops(&t);
    t = collapsed;
    let d = context::apply(&t, &screen);
    let s = term_snapper::snap(&d.text, &known, &screen);
    t = s.text;
    // Begriffe mit Punkt („Next.js“) kann das Wort-Snapping nicht treffen: exakte Schreibweise wie bisher
    let dotted: Vec<String> = known.iter().filter(|k| k.contains('.')).cloned().collect();
    if !dotted.is_empty() {
        t = snap_terms(&t, &dotted, &BTreeMap::new());
    }
    let mut snapped = d.changed;
    for x in s.snapped {
        if !snapped.contains(&x) {
            snapped.push(x);
        }
    }
    PostprocessResult { text: t, snapped, loops }
}

pub fn process(text: &str, terms: &[String], aliases: &BTreeMap<String, String>, screen_terms: &[String]) -> String {
    run(text, terms, aliases, screen_terms).text
}

/// Sanfte Nachbearbeitung (`style = light`): lässt gesprochene Füllwörter und Wiederholungen stehen, wendet aber
/// gelernte Aliase, Leerraum-Aufräumen und Begriffs-Snapping an.
pub fn run_light(text: &str, terms: &[String], aliases: &BTreeMap<String, String>, screen_terms: &[String]) -> PostprocessResult {
    let (known, screen) = known_terms(terms, screen_terms);
    let mut t = tidy_spaces(&apply_aliases(text, aliases));
    let s = term_snapper::snap(&t, &known, &screen);
    t = s.text;
    let dotted: Vec<String> = known.iter().filter(|k| k.contains('.')).cloned().collect();
    if !dotted.is_empty() {
        t = snap_terms(&t, &dotted, &BTreeMap::new());
    }
    PostprocessResult { text: t, snapped: s.snapped, loops: 0 }
}

// MARK: Selbstkorrektur

const SC_PREPS: &str = r"am|um|im|ab|bis|für|von|vom|zum|zur|nach|vor|in|an|seit|gegen|ca\.|etwa";
/// Marker zwischen X und Y: Komma/Leerzeichen, optional „äh“, dann nein/nee/ich meine/… und optional „warte“
const SC_MARKER: &str = r"(?:\s*,\s*|\s+)(?:(?:äh|ähm),?\s+)?(?:nein|nee|ach nee|ach ne|oder nein|sorry|quatsch|korrektur|warte|ich meine)(?:,?\s+(?:warte|ich meine))?\s*[,:]?\s+";
const SC_UNITS: &str = "%|Prozent|€|Euro|Minuten|Stunden|Tage|Wochen|Monate|Jahre|km|kg|Leute|Personen|Stück|Seiten|Punkte";

fn correction_markers() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| {
        Regex::new(r"(?i)\b(nein|nee|warte|sorry|pardon|korrektur|quatsch|vergiss|ach ne|ach nee|oder besser|oder lieber|oder nein|kommando zurück|wobei nein|ich meine)\b")
            .expect("Korrektur-Marker")
    })
}

/// Enthält der Text einen gesprochenen Korrektur-Marker („nein“, „ich meine“, „warte“ …)?
pub fn has_self_correction(text: &str) -> bool {
    correction_markers().is_match(text).unwrap_or(false)
}

fn sc_rule(a: &str, b: &str) -> Regex {
    let p = format!(
        r"(?i)(?<![\p{{L}}\p{{N}}])(?<p1>(?:{SC_PREPS})\s+)?(?<a>{a})(?<m>{SC_MARKER})(?<p2>(?:{SC_PREPS})\s+)?(?<b>{b})(?![\p{{L}}\p{{N}}])"
    );
    Regex::new(&p).expect("Selbstkorrektur-Muster")
}

fn sc_rules() -> &'static [(&'static str, Regex)] {
    static R: OnceLock<Vec<(&'static str, Regex)>> = OnceLock::new();
    R.get_or_init(|| {
        let zahl = format!(r"\d+(?:[.,]\d+)?(?:\s?(?<u>{SC_UNITS}))?");
        let types: [(&'static str, String); 6] = [
            ("uhrzeit", r"\d{1,2}(?:[:.]\d{2})?\s?Uhr(?:\s\d{1,2}(?![\d:.]))?|\d{1,2}:\d{2}".to_string()),
            ("wochentag", r"(?:Montag|Dienstag|Mittwoch|Donnerstag|Freitag|Samstag|Sonntag)(?:abend|morgen|mittag|nachmittag|vormittag)?".to_string()),
            ("tag", "heute|morgen|übermorgen|gestern|vorgestern".to_string()),
            ("monat", "Januar|Februar|März|April|Mai|Juni|Juli|August|September|Oktober|November|Dezember".to_string()),
            ("quartal", "Q[1-4]".to_string()),
            ("zahl", zahl),
        ];
        types.into_iter().map(|(n, p)| (n, sc_rule(&p.replace("(?<u>", "(?<ua>"), &p.replace("(?<u>", "(?<ub>")))).collect()
    })
}

/// Erster eindeutiger Treffer „X, nein Y“ (gleicher Typ, bei Zahlen gleiche Einheit) über alle Regeln: (Bereich, Ersatz)
fn sc_first_match(text: &str, rules: &[(&str, &Regex)]) -> Option<(std::ops::Range<usize>, String)> {
    let mut best: Option<(std::ops::Range<usize>, String)> = None;
    for (name, rx) in rules {
        for caps in rx.captures_iter(text).flatten() {
            if *name == "zahl" {
                let unit = |g: &str| caps.name(g).map(|m| m.as_str().to_lowercase()).unwrap_or_default();
                if unit("ua") != unit("ub") {
                    continue;
                }
            }
            let whole = caps.get(0).expect("Gruppe 0");
            let prep = caps.name("p2").or_else(|| caps.name("p1")).map(|m| m.as_str()).unwrap_or("");
            let rep = format!("{prep}{}", caps.name("b").map(|m| m.as_str()).unwrap_or(""));
            if best.as_ref().is_none_or(|(r, _)| whole.start() < r.start) {
                best = Some((whole.range(), rep));
            }
            break;
        }
    }
    best
}

/// Gesprochene Selbstkorrektur „um 14 Uhr, äh nein, um 15 Uhr“ → „um 15 Uhr“ (Port von `SelfCorrectionRule.swift`).
/// Nur eindeutige Fälle: X direkt vor dem Marker, Y direkt dahinter, beide vom selben Typ (Uhrzeit, Wochentag, Tag, Monat,
/// Quartal, Zahl mit gleicher Einheit, Glossar-Name), danach kein weiterer Marker. Sonst `None`: der Text bleibt wörtlich.
pub fn self_correct(raw: &str, names: &[String]) -> Option<String> {
    if !has_self_correction(raw) {
        return None;
    }
    let mut alts: Vec<&String> = names.iter().filter(|n| n.chars().count() >= 3).collect();
    alts.sort_by_key(|n| std::cmp::Reverse(n.chars().count()));
    let name_rule = (!alts.is_empty()).then(|| {
        let alt = alts.iter().map(|n| fancy_regex::escape(n).into_owned()).collect::<Vec<_>>().join("|");
        sc_rule(&alt, &alt)
    });
    let mut rules: Vec<(&str, &Regex)> = sc_rules().iter().map(|(n, r)| (*n, r)).collect();
    if let Some(r) = &name_rule {
        rules.push(("name", r));
    }
    let mut text = raw.to_string();
    let mut changed = false;
    for _ in 0..4 {
        let Some((range, rep)) = sc_first_match(&text, &rules) else { break };
        text.replace_range(range, &rep);
        changed = true;
    }
    (changed && !has_self_correction(&text)).then_some(text)
}

/// Eigene Füllwörter eines Diktierprofils („halt“, „quasi“) als ganze Wörter entfernen, samt direkt folgendem Komma
pub fn strip_words(text: &str, words: &[String]) -> String {
    let alt: Vec<String> = words.iter().map(|w| w.trim()).filter(|w| !w.is_empty()).map(|w| fancy_regex::escape(w).into_owned()).collect();
    if alt.is_empty() {
        return text.to_string();
    }
    let Ok(re) = Regex::new(&format!(r"(?i)(?<![\p{{L}}\p{{N}}_-])(?:{})(?![\p{{L}}\p{{N}}_-])[ \t]*,?", alt.join("|"))) else {
        return text.to_string();
    };
    let out = trim_leading_punctuation(&tidy_spaces(re.replace_all(text, "").trim()));
    // Fiel das erste Wort eines großgeschriebenen Satzanfangs weg, beginnt der Rest groß
    let mut chars = out.chars();
    match (text.trim_start().chars().next(), chars.next()) {
        (Some(a), Some(b)) if is_upper(a) && is_lower(b) => b.to_uppercase().chain(chars).collect(),
        _ => out,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_correction_resolves_typed_spoken_fixes() {
        let n: Vec<String> = vec!["Mauritz".into(), "Jana".into()];
        assert_eq!(self_correct("Treffen um 14 Uhr, äh nein, um 15 Uhr.", &n).as_deref(), Some("Treffen um 15 Uhr."));
        assert_eq!(self_correct("Wir landen am Montag, ich meine Dienstag in Berlin", &n).as_deref(), Some("Wir landen am Dienstag in Berlin"));
        assert_eq!(self_correct("Ziel für Q3, nein Q4", &n).as_deref(), Some("Ziel für Q4"));
        assert_eq!(self_correct("Schick es an Jana, nein warte, an Mauritz", &n).as_deref(), Some("Schick es an Mauritz"));
        // Zahl mit anderer Einheit: nicht eindeutig
        assert_eq!(self_correct("Es sind 5 km, nein 7 kg", &n), None);
        // „nein“ als Inhalt bleibt
        assert_eq!(self_correct("Er hat nein gesagt", &n), None);
        assert_eq!(self_correct("Alles klar", &n), None);
    }

    #[test]
    fn profile_fillers_are_removed_as_whole_words() {
        let w: Vec<String> = vec!["halt".into(), "quasi".into()];
        assert_eq!(strip_words("Das ist halt, quasi fertig. Haltestelle bleibt.", &w), "Das ist fertig. Haltestelle bleibt.");
        assert_eq!(strip_words("Halt so geht das.", &w), "So geht das.");
        assert_eq!(strip_words("unverändert", &[]), "unverändert");
    }

    fn none() -> BTreeMap<String, String> {
        BTreeMap::new()
    }

    #[test]
    fn fillers_and_spaces() {
        assert_eq!(strip_fillers("Das ist, ähm, gut."), "Das ist, gut.");
        assert_eq!(strip_fillers("Ähm hallo  Welt ."), "Hallo Welt.");
        assert_eq!(strip_fillers("500 hm Höhe"), "500 hm Höhe");
    }

    #[test]
    fn loops_collapse() {
        assert_eq!(collapse_loops("Bitte. Bitte. Bitte. Bitte"), ("Bitte.".to_string(), 1));
        assert_eq!(collapse_loops("sehr sehr gut").0, "sehr sehr gut");
    }

    #[test]
    fn context_cases_from_swift_tests() {
        let p = |s: &str| process(s, &[], &none(), &[]);
        assert_eq!(p("Cloud Code und Cloud Opus testen"), "Claude Code und Claude Opus testen");
        assert_eq!(p("Mein Cloud-Abo ist fast am Limit."), "Mein Claude-Abo ist fast am Limit.");
        assert_eq!(p("Leg das einfach ins Sport."), "Leg das einfach ins Board.");
        assert_eq!(p("Im HYROX-Kurs brauchen wir noch zwei Cadillacs."), "Im HYROX-Kurs brauchen wir noch zwei Kettlebells.");
        for keep in [
            "Die Dateien liegen in der Cloud als Backup.",
            "Wir gehen heute Abend zum Sport.",
            "Alle Trainer sind an Bord.",
            "Er fährt einen alten Cadillac in der Garage.",
            "Weil es in der Google Cloud liegt.",
            "Open https://cloud.google.com/docs",
            "Mr. Bennett wohnt in London.",
            "Tante Frieda kommt am Sonntag zu Besuch.",
        ] {
            assert_eq!(p(keep), keep, "{keep}");
        }
    }
}
