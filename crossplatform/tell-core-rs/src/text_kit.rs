//! Zeichenklassen und Textwerkzeuge mit der Semantik der früheren Python-Nachbearbeitung (`str.isalpha`, `\w`, `\d`,
//! `casefold`, `difflib.SequenceMatcher`), 1:1 aus `TextKit.swift`. Gearbeitet wird auf Unicode-Skalaren (`char`).

use regex::Regex;
use std::sync::OnceLock;

fn category(cell: &'static OnceLock<Regex>, pattern: &str, c: char) -> bool {
    let re = cell.get_or_init(|| Regex::new(pattern).expect("Kategorie-Muster"));
    let mut buf = [0u8; 4];
    re.is_match(c.encode_utf8(&mut buf))
}

static LETTER: OnceLock<Regex> = OnceLock::new();
static DECIMAL: OnceLock<Regex> = OnceLock::new();
static SPACE_SEPARATOR: OnceLock<Regex> = OnceLock::new();
static MARK: OnceLock<Regex> = OnceLock::new();
static PUNCT: OnceLock<Regex> = OnceLock::new();

/// `str.isalpha` für ein Zeichen: Kategorien Lu, Ll, Lt, Lm, Lo
pub fn is_alpha(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_alphabetic();
    }
    category(&LETTER, r"^\p{L}$", c)
}

/// `\d` in einem Python-`str`-Muster: Dezimalziffer (Kategorie Nd)
pub fn is_decimal(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_digit();
    }
    category(&DECIMAL, r"^\p{Nd}$", c)
}

pub fn is_numeric(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_digit();
    }
    c.is_numeric()
}

/// `str.isalnum` für ein Zeichen
pub fn is_alnum(c: char) -> bool {
    is_alpha(c) || is_numeric(c)
}

/// `\w` in einem Python-`str`-Muster
pub fn is_word(c: char) -> bool {
    c == '_' || is_alnum(c)
}

/// `[^\W\d_]`: Wortzeichen ohne Dezimalziffer und Unterstrich
pub fn is_letterish(c: char) -> bool {
    is_alnum(c) && !is_decimal(c)
}

pub fn is_upper(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_uppercase();
    }
    c.is_uppercase()
}

pub fn is_lower(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_lowercase();
    }
    c.is_lowercase()
}

pub fn is_space(c: char) -> bool {
    match c as u32 {
        0x20 | 0x09..=0x0D | 0x1C..=0x1F | 0x85 | 0xA0 => true,
        v => v > 0x7F && c.is_whitespace(),
    }
}

/// Swift `Character.isNewline`
pub fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\u{0B}' | '\u{0C}' | '\r' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// `CharacterSet.whitespaces`: Zs, Tab und U+200B (wie Foundation; ohne Zeilenumbrüche)
pub fn is_horizontal_space(c: char) -> bool {
    c == '\t' || c == ' ' || c == '\u{200B}' || (!c.is_ascii() && category(&SPACE_SEPARATOR, r"^\p{Zs}$", c))
}

/// `CharacterSet.whitespacesAndNewlines`
pub fn is_whitespace_or_newline(c: char) -> bool {
    is_horizontal_space(c) || is_newline(c)
}

pub fn is_mark(c: char) -> bool {
    !c.is_ascii() && category(&MARK, r"^\p{M}$", c)
}

/// `CharacterSet.punctuationCharacters`: Kategorien Pc, Pd, Ps, Pe, Pi, Pf, Po
pub fn is_punctuation(c: char) -> bool {
    if c.is_ascii() {
        return c.is_ascii_punctuation() && !"$+<=>^`|~".contains(c);
    }
    category(&PUNCT, r"^\p{P}$", c)
}

/// `CharacterSet.alphanumerics`: Buchstaben, Zeichen-Markierungen, Zahlen
pub fn is_alphanumeric_set(c: char) -> bool {
    is_alpha(c) || is_mark(c) || is_numeric(c)
}

pub fn trim_whitespace_newlines(s: &str) -> &str {
    s.trim_matches(is_whitespace_or_newline)
}

pub fn trim_horizontal(s: &str) -> &str {
    s.trim_matches(is_horizontal_space)
}

/// `s[:1].isupper()`
pub fn starts_upper(s: &[char]) -> bool {
    s.first().map(|c| is_upper(*c)).unwrap_or(false)
}

/// `str.isupper()`: mindestens ein Buchstabe mit Groß/Klein, keiner davon klein
pub fn is_upper_string(s: &str) -> bool {
    let mut cased = false;
    for c in s.chars() {
        if is_lower(c) {
            return false;
        }
        if is_upper(c) {
            cased = true;
        }
    }
    cased
}

pub fn is_alpha_string(s: &str) -> bool {
    !s.is_empty() && s.chars().all(is_alpha)
}

pub fn is_alnum_slice(s: &[char]) -> bool {
    !s.is_empty() && s.iter().all(|c| is_alnum(*c))
}

/// `str.casefold()` für alles, was in Diktaten vorkommt (klein, ß/ẞ → ss)
pub fn casefold(s: &str) -> String {
    let lower = s.to_lowercase();
    if lower.is_ascii() {
        return lower;
    }
    lower.replace('ß', "ss").replace('ẞ', "ss")
}

/// `re.findall(r"\d+", s)`
pub fn digit_runs(s: &[char]) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for &c in s {
        if is_decimal(c) {
            cur.push(c);
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

pub fn chars_to_string(s: &[char]) -> String {
    s.iter().collect()
}

/// Port von `difflib.SequenceMatcher(None, a, b, autojunk=False)`: dieselben Blöcke, dieselben Opcodes, dieselbe `ratio()`
/// wie Python (Ratcliff/Obershelp, nicht LCS).
pub struct SequenceMatcher<'a, T: PartialEq> {
    a: &'a [T],
    b: &'a [T],
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tag {
    Equal,
    Replace,
    Delete,
    Insert,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Opcode {
    pub tag: Tag,
    pub i1: usize,
    pub i2: usize,
    pub j1: usize,
    pub j2: usize,
}

impl<'a, T: PartialEq> SequenceMatcher<'a, T> {
    pub fn new(a: &'a [T], b: &'a [T]) -> Self {
        Self { a, b }
    }

    /// `find_longest_match` ohne Junk: früheste längste Übereinstimmung (nur echtes `>` ersetzt, wie Python)
    fn longest_match(&self, alo: usize, ahi: usize, blo: usize, bhi: usize, prev: &mut Vec<usize>, cur: &mut Vec<usize>) -> (usize, usize, usize) {
        let (mut besti, mut bestj, mut bestsize) = (alo, blo, 0usize);
        let width = bhi - blo;
        for x in 0..=width {
            prev[x] = 0;
        }
        for i in alo..ahi {
            let ai = &self.a[i];
            cur[0] = 0;
            for j in blo..bhi {
                let x = j - blo + 1;
                if self.b[j] == *ai {
                    let k = prev[x - 1] + 1;
                    cur[x] = k;
                    if k > bestsize {
                        besti = i + 1 - k;
                        bestj = j + 1 - k;
                        bestsize = k;
                    }
                } else {
                    cur[x] = 0;
                }
            }
            std::mem::swap(prev, cur);
        }
        (besti, bestj, bestsize)
    }

    pub fn matching_blocks(&self) -> Vec<(usize, usize, usize)> {
        let mut queue = vec![(0usize, self.a.len(), 0usize, self.b.len())];
        let mut blocks: Vec<(usize, usize, usize)> = Vec::new();
        let mut prev = vec![0usize; self.b.len() + 1];
        let mut cur = prev.clone();
        while let Some((alo, ahi, blo, bhi)) = queue.pop() {
            let (i, j, k) = self.longest_match(alo, ahi, blo, bhi, &mut prev, &mut cur);
            if k > 0 {
                blocks.push((i, j, k));
                if alo < i && blo < j {
                    queue.push((alo, i, blo, j));
                }
                if i + k < ahi && j + k < bhi {
                    queue.push((i + k, ahi, j + k, bhi));
                }
            }
        }
        blocks.sort();
        let mut merged: Vec<(usize, usize, usize)> = Vec::new();
        let (mut i1, mut j1, mut k1) = (0usize, 0usize, 0usize);
        for (i2, j2, k2) in blocks {
            if i1 + k1 == i2 && j1 + k1 == j2 {
                k1 += k2;
            } else {
                if k1 > 0 {
                    merged.push((i1, j1, k1));
                }
                (i1, j1, k1) = (i2, j2, k2);
            }
        }
        if k1 > 0 {
            merged.push((i1, j1, k1));
        }
        merged.push((self.a.len(), self.b.len(), 0));
        merged
    }

    pub fn ratio(&self) -> f64 {
        let total = self.a.len() + self.b.len();
        if total == 0 {
            return 1.0;
        }
        let m: usize = self.matching_blocks().iter().map(|b| b.2).sum();
        2.0 * m as f64 / total as f64
    }

    pub fn opcodes(&self) -> Vec<Opcode> {
        let (mut i, mut j) = (0usize, 0usize);
        let mut out = Vec::new();
        for (ai, bj, size) in self.matching_blocks() {
            let tag = if i < ai && j < bj {
                Some(Tag::Replace)
            } else if i < ai {
                Some(Tag::Delete)
            } else if j < bj {
                Some(Tag::Insert)
            } else {
                None
            };
            if let Some(tag) = tag {
                out.push(Opcode { tag, i1: i, i2: ai, j1: j, j2: bj });
            }
            i = ai + size;
            j = bj + size;
            if size > 0 {
                out.push(Opcode { tag: Tag::Equal, i1: ai, i2: i, j1: bj, j2: j });
            }
        }
        out
    }
}

/// `SequenceMatcher(None, a, b, autojunk=False).ratio()` auf zwei Zeichenfolgen
pub fn ratio_str(a: &str, b: &str) -> f64 {
    let (x, y): (Vec<char>, Vec<char>) = (a.chars().collect(), b.chars().collect());
    SequenceMatcher::new(&x, &y).ratio()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classes() {
        assert!(is_alpha('ä') && is_alpha('Z') && !is_alpha('1') && !is_alpha('_'));
        assert!(is_decimal('٣') && is_decimal('7') && !is_decimal('a'));
        assert!(is_word('_') && is_word('ß') && !is_word('-'));
        assert!(is_space('\u{a0}') && is_space(' ') && !is_space('a'));
        assert_eq!(casefold("Straße ẞ"), "strasse ss");
        assert!(is_upper_string("HYROX") && !is_upper_string("HyROX") && !is_upper_string("123"));
    }

    #[test]
    fn matcher_matches_difflib() {
        // difflib.SequenceMatcher(None, "abxcd", "abcd").ratio() == 8/9
        assert!((ratio_str("abxcd", "abcd") - 8.0 / 9.0).abs() < 1e-12);
        assert_eq!(ratio_str("", ""), 1.0);
        let a: Vec<char> = "qabxcd".chars().collect();
        let b: Vec<char> = "abycdf".chars().collect();
        let ops = SequenceMatcher::new(&a, &b).opcodes();
        let tags: Vec<Tag> = ops.iter().map(|o| o.tag).collect();
        assert_eq!(tags, vec![Tag::Delete, Tag::Equal, Tag::Replace, Tag::Equal, Tag::Insert]);
    }
}
