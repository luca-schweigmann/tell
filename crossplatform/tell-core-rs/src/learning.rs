//! Lernen aus einer Korrektur („Korrektur melden“, Auto-Lernen): 1:1-Port von `CorrectionLearning.swift` und der
//! Lernregeln aus `LocalGlossaryStore.swift`. Aus (Erkennung, korrigierter Text) entstehen „gehört → Schreibweise“-Paare.
//! Markenförmige Schreibweisen (Ziffer, Bindestrich, CamelCase, Akronym, mehrere großgeschriebene Wörter) werden sofort Alias;
//! ein einzelnes großgeschriebenes Wort, das ähnlich klingt („Fussel“ → „Vercel“), kommt sofort ins Glossar, Alias beim 2. Mal.

use crate::term_snapper;
use crate::text_kit::*;
use std::collections::HashSet;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Mapping {
    pub heard: String,
    pub canonical: String,
    pub strong: bool,
}

const COMMON: [&str; 17] = ["ich", "du", "wir", "der", "die", "das", "und", "oder", "aber", "bitte", "am", "um", "im", "in", "mit", "für", "auf"];

/// `_w`: Wörter, die mit einem Wortzeichen beginnen und Punkt/Bindestrich enthalten dürfen
pub fn words(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for c in s.chars() {
        if is_word(c) || (!cur.is_empty() && (c == '.' || c == '-')) {
            cur.push(c);
            continue;
        }
        if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn rstrip<'a>(s: &'a str, chars: &[char]) -> &'a str {
    s.trim_end_matches(|c| chars.contains(&c))
}

fn term_like(span: &str, sentence_start: bool) -> bool {
    let ws: Vec<&str> = span.split(char::is_whitespace).filter(|w| !w.is_empty()).collect();
    if ws.is_empty() || ws.len() > 4 {
        return false;
    }
    if ws.len() == 1 && COMMON.contains(&casefold(ws[0]).as_str()) {
        return false;
    }
    for w in &ws {
        let u: Vec<char> = w.chars().collect();
        if u.iter().any(|c| is_decimal(*c)) || w.contains('-') {
            return true;
        }
        if u.windows(2).any(|p| "abcdefghijklmnopqrstuvwxyzäöü".contains(p[0]) && "ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÜ".contains(p[1])) {
            return true;
        }
        if u.len() >= 2 && is_upper_string(w) {
            return true;
        }
    }
    ws.len() > 1 && ws.iter().all(|w| starts_upper(&w.chars().collect::<Vec<_>>())) && !sentence_start
}

pub fn sounds_alike(a: &str, b: &str, threshold: f64) -> bool {
    ratio_str(&term_snapper::phon(a), &term_snapper::phon(b)) >= threshold
}

/// `extract(raw, corrected)`: raw = Erkennung (vor der Nachbearbeitung)
pub fn extract(raw: &str, corrected: &str) -> Vec<Mapping> {
    // Satzpunkte auf beiden Seiten weg: Sonst gilt das letzte Wort („Nachricht.“) immer als geändert und wird gelernt.
    let a: Vec<String> = words(raw).iter().map(|w| rstrip(w, &['.']).to_string()).collect();
    let b = words(corrected);
    let al: Vec<String> = a.iter().map(|w| casefold(w)).collect();
    let bl: Vec<String> = b.iter().map(|w| rstrip(&casefold(w), &['.']).to_string()).collect();
    let mut out = Vec::new();
    for op in SequenceMatcher::new(&al, &bl).opcodes() {
        if op.tag != Tag::Replace {
            continue;
        }
        let heard = a[op.i1..op.i2].join(" ");
        let canon = rstrip(&b[op.j1..op.j2].join(" "), &['.', ',']).to_string();
        if heard.is_empty() || casefold(&heard) == casefold(&canon).replace('-', " ") {
            continue;
        }
        if op.i2 - op.i1 > 5 {
            continue;
        }
        if term_like(&canon, op.j1 == 0) {
            out.push(Mapping { heard: casefold(&heard), canonical: canon, strong: true });
        } else if canon.split(char::is_whitespace).filter(|w| !w.is_empty()).count() == 1
            && starts_upper(&canon.chars().collect::<Vec<_>>())
            && !COMMON.contains(&casefold(&canon).as_str())
            && sounds_alike(&heard, &canon, 0.6)
        {
            out.push(Mapping { heard: casefold(&heard), canonical: canon, strong: false });
        }
    }
    out
}

/// `changed_words(polished, corrected)`: Wörter, die der Nutzer im eingefügten Text wirklich geändert hat
pub fn changed_words(polished: &str, corrected: &str) -> HashSet<String> {
    let a: Vec<String> = words(polished).iter().map(|w| casefold(w)).collect();
    let b = words(corrected);
    let bl: Vec<String> = b.iter().map(|w| casefold(w)).collect();
    let mut out = HashSet::new();
    for op in SequenceMatcher::new(&a, &bl).opcodes() {
        if op.tag == Tag::Replace || op.tag == Tag::Insert {
            for w in &b[op.j1..op.j2] {
                for p in w.split(|c: char| c == '-' || c.is_whitespace()).filter(|p| !p.is_empty()) {
                    let t = casefold(p);
                    let t = t.trim_matches('.');
                    if !t.is_empty() {
                        out.insert(t.to_string());
                    }
                }
            }
        }
    }
    out
}

// MARK: Lernstärke (LocalGlossaryStore.learnStrength)

/// Grober deutscher Lautschlüssel (Port von `glossary_learn.phon`, einfache Variante des Glossar-Stores)
fn phonetic(s: &str) -> Vec<char> {
    let mut t = s.to_lowercase();
    for (a, b) in [
        ("sch", "s"), ("ph", "f"), ("th", "t"), ("ck", "k"), ("qu", "kw"), ("ai", "ei"), ("ey", "ei"), ("ay", "ei"), ("ie", "i"),
        ("y", "i"), ("w", "v"), ("v", "f"), ("z", "s"), ("ß", "s"), ("x", "ks"), ("dt", "t"), ("h", ""),
    ] {
        t = t.replace(a, b);
    }
    let chars: Vec<char> = t.chars().collect();
    let mut c2 = String::new();
    for (i, c) in chars.iter().enumerate() {
        if *c == 'c' {
            c2.push(if matches!(chars.get(i + 1), Some('e') | Some('i') | Some('j')) { 's' } else { 'k' });
        } else {
            c2.push(*c);
        }
    }
    let mut out: Vec<char> = Vec::new();
    for ch in c2.chars() {
        if out.last() != Some(&ch) {
            out.push(ch);
        }
    }
    out
}

/// Ähnlichkeit der Lautschlüssel ≥ 0,6 (2·LCS / Summe der Längen)
pub fn store_sounds_alike(a: &str, b: &str, threshold: f64) -> bool {
    let (x, y) = (phonetic(a), phonetic(b));
    if x.is_empty() || y.is_empty() {
        return false;
    }
    let mut dp = vec![vec![0usize; y.len() + 1]; x.len() + 1];
    for i in 1..=x.len() {
        for j in 1..=y.len() {
            dp[i][j] = if x[i - 1] == y[j - 1] { dp[i - 1][j - 1] + 1 } else { dp[i - 1][j].max(dp[i][j - 1]) };
        }
    }
    2.0 * dp[x.len()][y.len()] as f64 / (x.len() + y.len()) as f64 >= threshold
}

/// Some(true) = sofort Alias, Some(false) = Begriff sofort, Alias beim zweiten Mal, None = nicht lernen.
pub fn learn_strength(heard: &str, fixed: &str) -> Option<bool> {
    let words: Vec<&str> = fixed.split(char::is_whitespace).filter(|w| !w.is_empty()).collect();
    if words.is_empty() || words.len() > 4 {
        return None;
    }
    if heard.to_lowercase() == fixed.to_lowercase() {
        return words.iter().any(|w| w.chars().skip(1).any(is_upper)).then_some(true);
    }
    if words.len() == 1 && COMMON.contains(&fixed.to_lowercase().as_str()) {
        return None;
    }
    for w in &words {
        let chars: Vec<char> = w.chars().collect();
        if chars.iter().any(|c| is_numeric(*c)) || w.contains('-') {
            return Some(true);
        }
        if chars.len() >= 2 && chars.iter().all(|c| !is_alpha(*c) || is_upper(*c)) && chars.iter().any(|c| is_alpha(*c)) {
            return Some(true);
        }
        if chars.windows(2).any(|p| is_lower(p[0]) && is_upper(p[1])) {
            return Some(true);
        }
    }
    if words.len() > 1 && words.iter().all(|w| w.chars().next().map(is_upper).unwrap_or(false)) {
        return Some(true);
    }
    if words.len() == 1 && fixed.chars().next().map(is_upper).unwrap_or(false) && store_sounds_alike(heard, fixed, 0.6) {
        return Some(false);
    }
    None
}

/// Auto-Lernen nach dem Einfügen: das Feld beim Einfügen (`baseline`, enthält `inserted`) gegen das Feld jetzt. Liefert,
/// was der Nutzer aus dem Diktat gemacht hat, wenn er es *korrigiert* hat: Text davor und dahinter unverändert, das Diktat
/// selbst geändert, aber nicht gelöscht oder völlig neu geschrieben. Sonst `None` (nichts zu lernen).
pub fn edited_dictation(baseline: &str, inserted: &str, current: &str) -> Option<String> {
    let inserted = inserted.trim();
    if inserted.is_empty() || baseline == current {
        return None;
    }
    let pos = baseline.rfind(inserted)?;
    let (before, after) = (&baseline[..pos], &baseline[pos + inserted.len()..]);
    if current.len() < before.len() + after.len() || !current.starts_with(before) || !current.ends_with(after) {
        return None;
    }
    let middle = current[before.len()..current.len() - after.len()].trim();
    if middle.is_empty() || middle == inserted {
        return None;
    }
    let (old, new) = (words(inserted).len(), words(middle).len());
    if new == 0 || new * 2 < old || new > old * 2 + 2 {
        return None; // weitgehend gelöscht oder umgeschrieben: keine Korrektur
    }
    let changed = changed_words(inserted, middle).len();
    (changed * 2 <= new.max(1) + 1).then(|| middle.to_string())
}

#[cfg(test)]
mod edit_tests {
    use super::*;

    #[test]
    fn only_real_corrections_inside_the_dictation_count() {
        let base = "Hallo Team, wir nutzen super base für das Backend. Gruß";
        let ins = "wir nutzen super base für das Backend.";
        let fixed = "Hallo Team, wir nutzen Supabase für das Backend. Gruß";
        assert_eq!(edited_dictation(base, ins, fixed).as_deref(), Some("wir nutzen Supabase für das Backend."));
        assert_eq!(edited_dictation(base, ins, base), None, "nichts geändert");
        assert_eq!(edited_dictation(base, ins, "Hallo Team,  Gruß"), None, "gelöscht");
        assert_eq!(edited_dictation(base, ins, "Anders: wir nutzen Supabase für das Backend. Gruß"), None, "Text davor geändert");
        assert_eq!(edited_dictation(base, ins, "Hallo Team, komplett neu geschrieben ohne jeden Bezug hier. Gruß"), None, "umgeschrieben");
        assert_eq!(edited_dictation(base, "fehlt", fixed), None);
    }
}
