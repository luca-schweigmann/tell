//! Einheitliches Ergebnis einer Erkennung und die Regeln darum, für Windows, Linux und Android. TellCore (Mac, iOS) rechnet
//! dasselbe in `TranscriptionResult.swift`; Tabellen, Schwellen und Fälle stehen in `contract/asr-outcome-v1.json`, beide
//! Seiten testen gegen diese Datei.
//!
//! 1. Fremde Schrift heißt „nicht verstanden“: Der Text wird nicht eingefügt, die Aufnahme bleibt. Kein zweiter Lauf in einer
//!    geratenen Sprache, der erfand auf verrauschten Kurzclips nur neuen Text.
//! 2. Kommt für die Länge zu wenig Text zurück, wird einmal an den Sprechpausen geteilt und stückweise neu erkannt
//!    (`with_pause_rerun`). Das längere Ergebnis gilt.
//! 3. Eine gewählte Sprache geht fest an die Engine, mehrere als `auto` mit den erlaubten Schriften, keine als `auto` ohne Sperre.

use super::{has_speech, AsrError, COHERE_LANGUAGES};

pub const LANGUAGE_AUTO: &str = "auto";

// MARK: Schriften

struct Script {
    name: &'static str,
    ranges: &'static [(u32, u32)],
}

/// Alles außer Latein. Zeichen ohne Eintrag (Latein, Ziffern, Satzzeichen, Emoji) sind immer erlaubt.
const SCRIPTS: &[Script] = &[
    Script { name: "greek", ranges: &[(0x0370, 0x03FF), (0x1F00, 0x1FFF)] },
    Script { name: "cyrillic", ranges: &[(0x0400, 0x052F), (0x1C80, 0x1C8F), (0x2DE0, 0x2DFF), (0xA640, 0xA69F)] },
    Script { name: "armenian", ranges: &[(0x0531, 0x058A), (0xFB13, 0xFB17)] },
    Script { name: "hebrew", ranges: &[(0x0591, 0x05F4), (0xFB1D, 0xFB4F)] },
    Script { name: "arabic", ranges: &[(0x0620, 0x065F), (0x066E, 0x06D3), (0x06D5, 0x06FF), (0x0750, 0x077F), (0x08A0, 0x08FF), (0xFB50, 0xFDFF), (0xFE70, 0xFEFC)] },
    Script { name: "devanagari", ranges: &[(0x0900, 0x0963), (0x0966, 0x097F), (0xA8E0, 0xA8FF)] },
    Script { name: "bengali", ranges: &[(0x0980, 0x09FF)] },
    Script { name: "gurmukhi", ranges: &[(0x0A00, 0x0A7F)] },
    Script { name: "gujarati", ranges: &[(0x0A80, 0x0AFF)] },
    Script { name: "tamil", ranges: &[(0x0B80, 0x0BFF)] },
    Script { name: "telugu", ranges: &[(0x0C00, 0x0C7F)] },
    Script { name: "kannada", ranges: &[(0x0C80, 0x0CFF)] },
    Script { name: "malayalam", ranges: &[(0x0D00, 0x0D7F)] },
    Script { name: "sinhala", ranges: &[(0x0D80, 0x0DFF)] },
    Script { name: "thai", ranges: &[(0x0E01, 0x0E3A), (0x0E40, 0x0E5B)] },
    Script { name: "lao", ranges: &[(0x0E81, 0x0EDF)] },
    Script { name: "myanmar", ranges: &[(0x1000, 0x109F)] },
    Script { name: "georgian", ranges: &[(0x10A0, 0x10FF), (0x1C90, 0x1CBF), (0x2D00, 0x2D2F)] },
    Script { name: "ethiopic", ranges: &[(0x1200, 0x139F)] },
    Script { name: "khmer", ranges: &[(0x1780, 0x17FF)] },
    Script { name: "hangul", ranges: &[(0x1100, 0x11FF), (0x3130, 0x318F), (0xA960, 0xA97F), (0xAC00, 0xD7FF)] },
    Script { name: "hiragana", ranges: &[(0x3041, 0x309F)] },
    Script { name: "katakana", ranges: &[(0x30A1, 0x30FA), (0x30FC, 0x30FF), (0x31F0, 0x31FF), (0xFF66, 0xFF9D)] },
    Script { name: "han", ranges: &[(0x2E80, 0x2FDF), (0x3005, 0x3007), (0x3100, 0x312F), (0x31A0, 0x31BF), (0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xF900, 0xFAFF), (0x20000, 0x3FFFF)] },
];

/// Schriften einer Sprache neben Latein; `None` = unbekannte Sprache, dann wird nichts gesperrt
fn scripts_of(code: &str) -> Option<&'static [&'static str]> {
    Some(match code {
        "de" | "en" | "es" | "fr" | "it" | "nl" | "pl" | "pt" | "vi" | "sv" | "da" | "no" | "nb" | "nn" | "fi" | "is" | "et" | "lv" | "lt" | "cs" | "sk" | "sl" | "hr" | "bs" | "hu" | "ro" | "tr" | "sq" | "ca" | "eu" | "gl" | "af" | "sw" | "id" | "ms" | "tl" | "fil" | "ga" | "cy" | "mt" | "lb" => &[],
        "ru" | "uk" | "bg" | "be" | "mk" | "sr" | "kk" => &["cyrillic"],
        "el" => &["greek"],
        "hy" => &["armenian"],
        "he" | "yi" => &["hebrew"],
        "ar" | "fa" | "ur" => &["arabic"],
        "hi" | "mr" | "ne" => &["devanagari"],
        "bn" => &["bengali"],
        "pa" => &["gurmukhi"],
        "gu" => &["gujarati"],
        "ta" => &["tamil"],
        "te" => &["telugu"],
        "kn" => &["kannada"],
        "ml" => &["malayalam"],
        "si" => &["sinhala"],
        "th" => &["thai"],
        "lo" => &["lao"],
        "my" => &["myanmar"],
        "ka" => &["georgian"],
        "am" => &["ethiopic"],
        "km" => &["khmer"],
        "ko" => &["hangul", "han"],
        "ja" => &["hiragana", "katakana", "han"],
        "zh" | "yue" => &["han"],
        _ => return None,
    })
}

fn script_of(c: char) -> Option<&'static str> {
    let c = c as u32;
    if c < 0x370 {
        return None;
    }
    SCRIPTS.iter().find(|s| s.ranges.iter().any(|(a, b)| (*a..=*b).contains(&c))).map(|s| s.name)
}

// MARK: Sprachwahl

/// Gewählte Diktiersprachen (Grundcodes wie `de`), in der Reihenfolge der Wahl. Leer = automatisch, ohne Schrift-Sperre.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LanguageSelection {
    codes: Vec<String>,
}

impl LanguageSelection {
    /// Liest die bisherige Einzelwahl (`auto`, `de`) und die Liste (`de,en`). `auto` in der Liste, nichts oder alle Sprachen
    /// der Engine heißt automatisch. Regionen zählen nicht (`de-DE` = `de`).
    pub fn parse(raw: &str) -> Self {
        Self::new(raw.split(','))
    }

    pub fn new<S: AsRef<str>>(items: impl IntoIterator<Item = S>) -> Self {
        let mut codes: Vec<String> = Vec::new();
        for item in items {
            let code = item.as_ref().trim().split(['-', '_']).next().unwrap_or_default().to_lowercase();
            if code == LANGUAGE_AUTO {
                return Self::default();
            }
            if !code.is_empty() && !codes.contains(&code) {
                codes.push(code);
            }
        }
        let all = COHERE_LANGUAGES.iter().filter(|l| **l != LANGUAGE_AUTO).all(|l| codes.iter().any(|c| c == l));
        if all { Self::default() } else { Self { codes } }
    }

    pub fn codes(&self) -> &[String] {
        &self.codes
    }

    /// Gespeicherte Form: `auto`, `de` oder `de,en`
    pub fn stored(&self) -> String {
        if self.codes.is_empty() { LANGUAGE_AUTO.into() } else { self.codes.join(",") }
    }

    /// Was die Engine bekommt: genau eine gewählte Sprache fest, sonst `auto`
    pub fn engine_language(&self) -> &str {
        match self.codes.as_slice() {
            [one] => one,
            _ => LANGUAGE_AUTO,
        }
    }

    /// Erlaubte Schriften neben Latein; `None` = keine Sperre
    pub fn scripts(&self) -> Option<Vec<&'static str>> {
        if self.codes.is_empty() {
            return None;
        }
        let mut out = Vec::new();
        for code in &self.codes {
            for script in scripts_of(code)? {
                if !out.contains(script) {
                    out.push(*script);
                }
            }
        }
        Some(out)
    }

    /// Erste Schrift im Text, die zu keiner gewählten Sprache passt. Latein gehört immer dazu (Marken, Fachwörter), und ein
    /// einzelner griechischer Buchstabe ist ein Formelzeichen (π, Δt, Ω).
    pub fn foreign_script(&self, text: &str) -> Option<&'static str> {
        let allowed = self.scripts()?;
        let mut greek = false;
        for c in text.chars() {
            let script = script_of(c);
            let again = greek;
            greek = script == Some("greek");
            if let Some(s) = script {
                if !allowed.contains(&s) && (s != "greek" || again) {
                    return Some(s);
                }
            }
        }
        None
    }
}

// MARK: Ergebnis

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AsrStatus {
    Ok,
    /// Es wurde gesprochen, aber das Modell hat es nicht verstanden: nichts einfügen, Aufnahme behalten
    NotUnderstood,
    Silent,
    Error,
}

impl AsrStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            AsrStatus::Ok => "ok",
            AsrStatus::NotUnderstood => "notUnderstood",
            AsrStatus::Silent => "silent",
            AsrStatus::Error => "error",
        }
    }
}

/// Ergebnis jeder Erkennung, gleich für alle Engines und Plattformen
#[derive(Debug, Clone, PartialEq)]
pub struct AsrOutcome {
    /// nur bei `Ok` gefüllt
    pub text: String,
    /// nur, wenn die Engine eine liefert (sherpa-onnx und Cohere tun es hier nicht), nie ein erfundener Wert
    pub confidence: Option<f32>,
    pub status: AsrStatus,
    pub reason: Option<String>,
}

impl AsrOutcome {
    /// `speech`: Enthält die Aufnahme Sprache? Wird nur bei leerem Text gefragt.
    pub fn judge(recognized: Result<&str, &AsrError>, languages: &LanguageSelection, speech: impl FnOnce() -> bool) -> Self {
        let none = |status, reason: String| Self { text: String::new(), confidence: None, status, reason: Some(reason) };
        let text = match recognized {
            Ok(t) => t.trim(),
            Err(e) => return none(AsrStatus::Error, e.to_string()),
        };
        if text.is_empty() {
            return if speech() { none(AsrStatus::NotUnderstood, "kein Text".into()) } else { none(AsrStatus::Silent, "keine Sprache".into()) };
        }
        match languages.foreign_script(text) {
            Some(script) => none(AsrStatus::NotUnderstood, format!("fremde Schrift ({script})")),
            None => Self { text: text.into(), confidence: None, status: AsrStatus::Ok, reason: None },
        }
    }
}

// MARK: Zweiter Lauf an den Sprechpausen

pub const RERUN_MIN_SECONDS: f64 = 4.0;
pub const RERUN_MIN_CHARS_PER_SECOND: f64 = 8.0;
const FRAME_MS: usize = 20;
/// wie `SpeechGate` in TellCore: laut = 10 dB über dem Grundrauschen (10-%-Perzentil) und über −45 dBFS
const FLOOR_QUANTILE: f64 = 0.1;
/// Bei kurzen Pausen liegt das 10-%-Perzentil schon in der Sprache. Deshalb höchstens 10 dB unter dem lauten Pegel (90 %).
const LOUD_QUANTILE: f64 = 0.9;
const MARGIN_DB: f32 = 10.0;
const MIN_DB: f32 = -45.0;
/// 300 ms Ruhe zwischen zwei lauten Stellen
const PAUSE_FRAMES: usize = 15;
/// kein Stück unter 1 s
const MIN_PIECE_FRAMES: usize = 50;

/// Zu wenig Text für die Länge? Bei fremder Schrift nie: Das ist „nicht verstanden“.
pub fn wants_rerun(text: &str, seconds: f64, languages: &LanguageSelection) -> bool {
    seconds >= RERUN_MIN_SECONDS && (text.trim().chars().count() as f64) < RERUN_MIN_CHARS_PER_SECOND * seconds && languages.foreign_script(text).is_none()
}

fn frame_db(samples: &[f32], frame: usize) -> Vec<f32> {
    samples
        .chunks_exact(frame)
        .map(|f| {
            let power = f.iter().map(|s| s * s).sum::<f32>() / frame as f32;
            if power > 1e-12 { 10.0 * power.log10() } else { -120.0 }
        })
        .collect()
}

/// Schnitte (Rahmen-Index) in der Mitte jeder Sprechpause; Stücke unter `MIN_PIECE_FRAMES` bleiben beim Nachbarn
pub fn pause_cuts(db: &[f32]) -> Vec<usize> {
    if db.is_empty() {
        return vec![];
    }
    let mut sorted = db.to_vec();
    sorted.sort_by(f32::total_cmp);
    let level = |quantile: f64| sorted[((db.len() - 1) as f64 * quantile) as usize];
    let threshold = (level(FLOOR_QUANTILE) + MARGIN_DB).min(level(LOUD_QUANTILE) - MARGIN_DB).max(MIN_DB);
    let (mut cuts, mut last_cut, mut last_loud) = (Vec::new(), 0, None::<usize>);
    for (i, level) in db.iter().enumerate() {
        if *level <= threshold {
            continue;
        }
        if let Some(loud) = last_loud {
            let quiet = i - loud - 1;
            let cut = loud + 1 + quiet / 2;
            if quiet >= PAUSE_FRAMES && cut - last_cut >= MIN_PIECE_FRAMES && db.len() - cut >= MIN_PIECE_FRAMES {
                cuts.push(cut);
                last_cut = cut;
            }
        }
        last_loud = Some(i);
    }
    cuts
}

/// Stücke verbinden; sie gelten nur, wenn sie mehr Text ergeben und keine fremde Schrift hineinbringen
pub fn choose_rerun(first: &str, pieces: &[String], languages: &LanguageSelection) -> String {
    let joined = pieces.iter().map(|p| p.trim()).filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" ");
    let longer = joined.chars().count() > first.trim().chars().count();
    if longer && languages.foreign_script(&joined).is_none() { joined } else { first.to_string() }
}

/// Erkennen und bei zu wenig Text einmal an den Sprechpausen geteilt wiederholen. Scheitert ein Stück, gilt der erste Text:
/// Der zweite Lauf kann ein Diktat nur ergänzen, nie kosten.
pub fn with_pause_rerun(samples: &[f32], rate: u32, languages: &LanguageSelection, run: &dyn Fn(&[f32]) -> Result<String, AsrError>) -> Result<String, AsrError> {
    let first = run(samples)?;
    if !wants_rerun(&first, samples.len() as f64 / rate.max(1) as f64, languages) || !has_speech(samples, rate) {
        return Ok(first);
    }
    let frame = (rate as usize * FRAME_MS / 1000).max(1);
    let cuts = pause_cuts(&frame_db(samples, frame));
    if cuts.is_empty() {
        return Ok(first);
    }
    let mut pieces = Vec::with_capacity(cuts.len() + 1);
    let mut start = 0;
    for end in cuts.iter().map(|c| c * frame).chain([samples.len()]) {
        match run(&samples[start..end]) {
            Ok(text) => pieces.push(text),
            Err(_) => return Ok(first),
        }
        start = end;
    }
    Ok(choose_rerun(&first, &pieces, languages))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::sync::Mutex;

    fn contract() -> Value {
        serde_json::from_str(include_str!("../../../../contract/asr-outcome-v1.json")).unwrap()
    }
    fn cases(name: &str) -> Vec<Value> {
        let list = contract()[name].as_array().unwrap().clone();
        assert!(!list.is_empty(), "{name}");
        list
    }
    fn languages(case: &Value) -> LanguageSelection {
        LanguageSelection::parse(case["languages"].as_str().unwrap())
    }

    #[test]
    fn contract_tables_and_limits_match() {
        let c = contract();
        let p = &c["params"];
        assert_eq!(p["min_seconds"], RERUN_MIN_SECONDS);
        assert_eq!(p["min_chars_per_second"], RERUN_MIN_CHARS_PER_SECOND);
        assert_eq!(p["frame_ms"], FRAME_MS);
        assert_eq!(p["floor_quantile"], FLOOR_QUANTILE);
        assert_eq!(p["loud_quantile"], LOUD_QUANTILE);
        assert_eq!(p["margin_db"], MARGIN_DB);
        assert_eq!(p["min_db"], MIN_DB);
        assert_eq!(p["pause_frames"], PAUSE_FRAMES);
        assert_eq!(p["min_piece_frames"], MIN_PIECE_FRAMES);
        let scripts = c["scripts"].as_object().unwrap();
        assert_eq!(scripts.len(), SCRIPTS.len());
        for s in SCRIPTS {
            let own: Vec<String> = s.ranges.iter().map(|(a, b)| format!("{a:04X}-{b:04X}")).collect();
            assert_eq!(scripts[s.name], serde_json::json!(own), "{}", s.name);
        }
        for (code, want) in c["languages"].as_object().unwrap() {
            assert_eq!(serde_json::json!(scripts_of(code)), *want, "{code}");
        }
        for code in COHERE_LANGUAGES.iter().filter(|c| **c != LANGUAGE_AUTO) {
            assert!(scripts_of(code).is_some(), "{code} ohne Schrift");
        }
    }

    #[test]
    fn contract_selection() {
        for case in cases("selection") {
            let s = LanguageSelection::parse(case["input"].as_str().unwrap());
            assert_eq!(serde_json::json!(s.codes()), case["languages"], "{case}");
            assert_eq!(s.engine_language(), case["engine"], "{case}");
            assert_eq!(serde_json::json!(s.scripts()), case["scripts"], "{case}");
            assert_eq!(LanguageSelection::parse(&s.stored()), s, "gespeichert und gelesen: {case}");
        }
    }

    #[test]
    fn contract_foreign_script() {
        for case in cases("foreign") {
            assert_eq!(serde_json::json!(languages(&case).foreign_script(case["text"].as_str().unwrap())), case["script"], "{case}");
        }
    }

    #[test]
    fn contract_rerun_decision() {
        for case in cases("rerun") {
            assert_eq!(wants_rerun(case["text"].as_str().unwrap(), case["seconds"].as_f64().unwrap(), &languages(&case)), case["rerun"], "{case}");
        }
    }

    #[test]
    fn contract_split() {
        for case in cases("split") {
            let mut db = Vec::new();
            for run in case["frames"].as_array().unwrap() {
                db.extend(vec![run[0].as_f64().unwrap() as f32; run[1].as_u64().unwrap() as usize]);
            }
            assert_eq!(serde_json::json!(pause_cuts(&db)), case["cuts"], "{case}");
        }
    }

    #[test]
    fn contract_choose() {
        for case in cases("choose") {
            let pieces: Vec<String> = serde_json::from_value(case["pieces"].clone()).unwrap();
            assert_eq!(choose_rerun(case["first"].as_str().unwrap(), &pieces, &languages(&case)), case["text"], "{case}");
        }
    }

    #[test]
    fn contract_outcome() {
        for case in cases("outcome") {
            let broken = AsrError::Decode("kaputt".into());
            let recognized = case["recognized"].as_str().ok_or(&broken);
            let o = AsrOutcome::judge(recognized, &languages(&case), || case["speech"].as_bool().unwrap());
            assert_eq!((o.status.as_str(), o.text.as_str()), (case["status"].as_str().unwrap(), case["text"].as_str().unwrap()), "{case}");
            assert_eq!(o.confidence, None);
            assert_eq!(o.reason.is_none(), o.status == AsrStatus::Ok, "{case}");
        }
    }

    /// Ton und Pause abwechselnd, in Sekunden
    fn audio(parts: &[(f32, f32)]) -> Vec<f32> {
        parts.iter().flat_map(|(level, s)| (0..(s * 16_000.0) as usize).map(move |i| if i % 2 == 0 { *level } else { -*level })).collect()
    }

    /// Erkennt die ganze Aufnahme nur zur Hälfte, die Stücke richtig
    fn dictate(samples: &[f32], whole: &str, pieces: &[Result<&str, ()>], languages: &str) -> (String, Vec<usize>) {
        let runs = Mutex::new(Vec::new());
        let text = with_pause_rerun(samples, 16_000, &LanguageSelection::parse(languages), &|s| {
            let mut runs = runs.lock().unwrap();
            runs.push(s.len());
            match runs.len() {
                1 => Ok(whole.to_string()),
                n => pieces[n - 2].map(str::to_string).map_err(|_| AsrError::Decode("Stück".into())),
            }
        })
        .unwrap();
        (text, runs.into_inner().unwrap())
    }

    #[test]
    fn a_lost_sentence_comes_back_and_no_sample_is_skipped() {
        let clip = audio(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
        let (text, runs) = dictate(&clip, "Ich komme morgen.", &[Ok("Ich komme morgen."), Ok("Please send me the file.")], "de,en");
        assert_eq!(text, "Ich komme morgen. Please send me the file.");
        assert_eq!(runs.len(), 3, "ein Lauf ganz, einer je Stück, kein dritter Durchgang");
        assert_eq!(runs[1] + runs[2], clip.len());
    }

    /// Alle Vertragsfälle als Ton durch die ganze Funktion: gleiche Schnitte wie auf den Pegeln (Swift: gleicher Test)
    #[test]
    fn contract_split_through_the_whole_function() {
        for case in cases("split") {
            let clip: Vec<f32> = case["frames"].as_array().unwrap().iter().flat_map(|part| {
                let level = 10f32.powf(part[0].as_f64().unwrap() as f32 / 20.0);
                (0..part[1].as_u64().unwrap() as usize * 320).map(move |i| if i % 2 == 0 { level } else { -level })
            }).collect();
            let cuts: Vec<usize> = case["cuts"].as_array().unwrap().iter().map(|c| c.as_u64().unwrap() as usize * 320).collect();
            let (_, runs) = dictate(&clip, "Ja.", &vec![Ok("Ja."); cuts.len() + 1], "de,en");
            let ends: Vec<usize> = runs[1..].iter().scan(0, |end, len| { *end += len; Some(*end) }).collect();
            let want: Vec<usize> = if cuts.is_empty() { vec![] } else { cuts.into_iter().chain([clip.len()]).collect() };
            assert_eq!(ends, want, "{}", case["why"]);
        }
    }

    #[test]
    fn the_shortest_pause_of_300_ms_brings_the_second_sentence_back() {
        let clip = audio(&[(0.1, 2.0), (0.000_316, 0.3), (0.1, 2.0)]);
        let (text, runs) = dictate(&clip, "Ja.", &[Ok("Ja."), Ok("Please send it.")], "de,en");
        assert_eq!((text.as_str(), runs), ("Ja. Please send it.", vec![215 * 320, 107 * 320, 108 * 320]));
    }

    #[test]
    fn normal_dictation_runs_exactly_once() {
        let clip = audio(&[(0.1, 2.0), (0.0, 0.6), (0.1, 2.0)]);
        let normal = "Das ist ein ganz normaler Satz mit genug Text.";
        assert_eq!(dictate(&clip, normal, &[], "de"), (normal.into(), vec![clip.len()]));
        let short = audio(&[(0.1, 1.5), (0.0, 0.6), (0.1, 1.5)]);
        assert_eq!(dictate(&short, "Ja.", &[], "de").1.len(), 1, "unter 4 s");
        let fluent = audio(&[(0.1, 6.0)]);
        assert_eq!(dictate(&fluent, "Ja.", &[], "de").1.len(), 1, "keine Sprechpause");
        assert_eq!(dictate(&vec![0.0; 6 * 16_000], "", &[], "de").1.len(), 1, "Stille");
    }

    #[test]
    fn a_failing_or_worse_second_run_keeps_the_first_text() {
        let clip = audio(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
        assert_eq!(dictate(&clip, "Ich komme.", &[Ok("Ich komme."), Err(())], "de").0, "Ich komme.");
        assert_eq!(dictate(&clip, "Ich komme.", &[Ok("Ich"), Ok("")], "de").0, "Ich komme.");
        assert_eq!(dictate(&clip, "Ich komme.", &[Ok("Ich komme."), Ok("何でしょう")], "de,en").0, "Ich komme.");
    }

    #[test]
    fn foreign_script_never_gets_a_second_run() {
        let clip = audio(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
        assert_eq!(dictate(&clip, "うん。", &[], "de,en"), ("うん。".into(), vec![clip.len()]));
    }
}
