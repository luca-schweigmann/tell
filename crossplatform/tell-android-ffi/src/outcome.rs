//! What may count as the text of a dictation. The rules of `contract/asr-outcome-v1.json`:
//!
//! 1. Text in a script none of the chosen languages uses was not understood. It
//!    is never inserted, and there is no second guess in another language.
//! 2. Too little text for the length: recognize once more, cut at the pauses.
//!    That run can only add to a dictation. If it fails, the first text stays.
//! 3. No chosen language means automatic, without any lock.
//!
//! The desktop core has the same rules as `asr::outcome`. `Careful` is the only
//! one to apply them here: the engine's `Watchdog` runs `without_second_pass`.
use std::sync::atomic::{AtomicBool, Ordering};
use tell_core::asr::{AsrEngine, AsrError, COHERE_LANGUAGES};

pub const AUTO: &str = "auto";
/// The code Kotlin gets instead of a text.
pub const NOT_UNDERSTOOD: &str = "notUnderstood";
/// What Parakeet v3, the only recognizer on Android, understands.
pub const OFFERED: [&str; 25] = [
    "de", "en", "bg", "hr", "cs", "da", "nl", "et", "fi", "fr", "el", "hu", "it", "lv", "lt", "mt",
    "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk",
];

type Script = (&'static str, &'static [(u32, u32)]);

/// Everything but Latin. Characters without an entry are allowed everywhere.
#[rustfmt::skip]
const SCRIPTS: &[Script] = &[
    ("greek", &[(0x0370, 0x03FF), (0x1F00, 0x1FFF)]),
    ("cyrillic", &[(0x0400, 0x052F), (0x1C80, 0x1C8F), (0x2DE0, 0x2DFF), (0xA640, 0xA69F)]),
    ("armenian", &[(0x0531, 0x058A), (0xFB13, 0xFB17)]),
    ("hebrew", &[(0x0591, 0x05F4), (0xFB1D, 0xFB4F)]),
    ("arabic", &[(0x0620, 0x065F), (0x066E, 0x06D3), (0x06D5, 0x06FF), (0x0750, 0x077F), (0x08A0, 0x08FF), (0xFB50, 0xFDFF), (0xFE70, 0xFEFC)]),
    ("devanagari", &[(0x0900, 0x0963), (0x0966, 0x097F), (0xA8E0, 0xA8FF)]),
    ("bengali", &[(0x0980, 0x09FF)]),
    ("gurmukhi", &[(0x0A00, 0x0A7F)]),
    ("gujarati", &[(0x0A80, 0x0AFF)]),
    ("tamil", &[(0x0B80, 0x0BFF)]),
    ("telugu", &[(0x0C00, 0x0C7F)]),
    ("kannada", &[(0x0C80, 0x0CFF)]),
    ("malayalam", &[(0x0D00, 0x0D7F)]),
    ("sinhala", &[(0x0D80, 0x0DFF)]),
    ("thai", &[(0x0E01, 0x0E3A), (0x0E40, 0x0E5B)]),
    ("lao", &[(0x0E81, 0x0EDF)]),
    ("myanmar", &[(0x1000, 0x109F)]),
    ("georgian", &[(0x10A0, 0x10FF), (0x1C90, 0x1CBF), (0x2D00, 0x2D2F)]),
    ("ethiopic", &[(0x1200, 0x139F)]),
    ("khmer", &[(0x1780, 0x17FF)]),
    ("hangul", &[(0x1100, 0x11FF), (0x3130, 0x318F), (0xA960, 0xA97F), (0xAC00, 0xD7FF)]),
    ("hiragana", &[(0x3041, 0x309F)]),
    ("katakana", &[(0x30A1, 0x30FA), (0x30FC, 0x30FF), (0x31F0, 0x31FF), (0xFF66, 0xFF9D)]),
    ("han", &[(0x2E80, 0x2FDF), (0x3005, 0x3007), (0x3100, 0x312F), (0x31A0, 0x31BF), (0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xF900, 0xFAFF), (0x20000, 0x3FFFF)]),
];

/// The scripts of a language besides Latin. `None` for an unknown language.
#[rustfmt::skip]
fn scripts_of(code: &str) -> Option<&'static [&'static str]> {
    Some(match code {
        "de" | "en" | "es" | "fr" | "it" | "nl" | "pl" | "pt" | "vi" | "sv" | "da" | "no" | "nb"
        | "nn" | "fi" | "is" | "et" | "lv" | "lt" | "cs" | "sk" | "sl" | "hr" | "bs" | "hu" | "ro"
        | "tr" | "sq" | "ca" | "eu" | "gl" | "af" | "sw" | "id" | "ms" | "tl" | "fil" | "ga"
        | "cy" | "mt" | "lb" => &[],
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
    let inside = |(_, ranges): &&Script| ranges.iter().any(|(a, b)| (*a..=*b).contains(&c));
    SCRIPTS.iter().find(inside).map(|(name, _)| *name)
}

/// The chosen dictation languages in the order of choice. Empty is automatic.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Languages(Vec<String>);

impl Languages {
    /// Reads the single value of older versions (`auto`, `de`) and a list (`de,en`).
    pub fn parse(stored: &str) -> Self {
        let mut codes: Vec<String> = Vec::new();
        for item in stored.split(',') {
            let base = item.trim().split(['-', '_']).next().unwrap_or_default();
            let code = base.to_lowercase();
            if code == AUTO {
                return Self::default();
            }
            if !code.is_empty() && !codes.contains(&code) {
                codes.push(code);
            }
        }
        let mut every = COHERE_LANGUAGES.iter().filter(|l| **l != AUTO);
        if every.all(|l| codes.iter().any(|c| c == l)) {
            return Self::default();
        }
        Self(codes)
    }

    /// Only what a user can mean: `auto` alone, or languages Tell knows.
    pub fn chosen(input: &str) -> Option<Self> {
        let all = Self::parse(input);
        let blank = input.split(',').any(|item| item.trim().is_empty());
        let input = input.trim().to_lowercase();
        let mixed = all.0.is_empty() && input != AUTO && input.contains(AUTO);
        let known = all.0.iter().all(|code| scripts_of(code).is_some());
        (known && !blank && !mixed).then_some(all)
    }

    pub fn stored(&self) -> String {
        if self.0.is_empty() {
            AUTO.into()
        } else {
            self.0.join(",")
        }
    }

    /// Both choices. Automatic already allows everything; on the other side it adds nothing.
    pub fn with(self, more: &Self) -> Self {
        if self.0.is_empty() || more.0.is_empty() {
            return self;
        }
        Self::parse(&[self.stored(), more.stored()].join(","))
    }

    /// `None`: no lock, because nothing is chosen or a language is unknown.
    pub fn scripts(&self) -> Option<Vec<&'static str>> {
        if self.0.is_empty() {
            return None;
        }
        let mut all = Vec::new();
        for code in &self.0 {
            for script in scripts_of(code)? {
                if !all.contains(script) {
                    all.push(*script);
                }
            }
        }
        Some(all)
    }

    /// The first script no chosen language uses. A single Greek letter is a symbol (π, Δt, Ω).
    pub fn foreign_script(&self, text: &str) -> Option<&'static str> {
        let allowed = self.scripts()?;
        let mut after_greek = false;
        for c in text.chars() {
            let script = script_of(c);
            let symbol = script == Some("greek") && !after_greek;
            after_greek = script == Some("greek");
            if let Some(name) = script.filter(|name| !symbol && !allowed.contains(name)) {
                return Some(name);
            }
        }
        None
    }
}

const MIN_SECONDS: f64 = 4.0;
const MIN_CHARS_PER_SECOND: f64 = 8.0;
const FRAME_MS: usize = 20;
const FLOOR_QUANTILE: f64 = 0.1;
const LOUD_QUANTILE: f64 = 0.9;
const MARGIN_DB: f32 = 10.0;
const MIN_DB: f32 = -45.0;
/// 300 ms of quiet between two loud spots.
const PAUSE_FRAMES: usize = 15;
/// No piece below one second.
const MIN_PIECE_FRAMES: usize = 50;

pub fn wants_rerun(text: &str, seconds: f64, languages: &Languages) -> bool {
    let chars = text.trim().chars().count() as f64;
    seconds >= MIN_SECONDS
        && chars < MIN_CHARS_PER_SECOND * seconds
        && languages.foreign_script(text).is_none()
}

fn levels(samples: &[f32], frame: usize) -> Vec<f32> {
    let level = |part: &[f32]| {
        let power = part.iter().map(|s| s * s).sum::<f32>() / frame as f32;
        if power > 1e-12 {
            10.0 * power.log10()
        } else {
            -120.0
        }
    };
    samples.chunks_exact(frame).map(level).collect()
}

/// Frame indices in the middle of every pause. Also empty for pure silence.
pub fn pause_cuts(levels: &[f32]) -> Vec<usize> {
    let Some(last) = levels.len().checked_sub(1) else {
        return Vec::new();
    };
    let mut sorted = levels.to_vec();
    sorted.sort_by(f32::total_cmp);
    let at = |quantile: f64| sorted[(last as f64 * quantile) as usize];
    let quiet = (at(FLOOR_QUANTILE) + MARGIN_DB)
        .min(at(LOUD_QUANTILE) - MARGIN_DB)
        .max(MIN_DB);
    let mut cuts = Vec::new();
    let (mut last_cut, mut last_loud) = (0, None::<usize>);
    for (i, _) in levels.iter().enumerate().filter(|(_, l)| **l > quiet) {
        if let Some(loud) = last_loud {
            let pause = i - loud - 1;
            let cut = loud + 1 + pause / 2;
            let whole =
                cut - last_cut >= MIN_PIECE_FRAMES && levels.len() - cut >= MIN_PIECE_FRAMES;
            if pause >= PAUSE_FRAMES && whole {
                cuts.push(cut);
                last_cut = cut;
            }
        }
        last_loud = Some(i);
    }
    cuts
}

/// The pieces count only if they say more and bring no foreign script.
pub fn choose(first: &str, pieces: &[String], languages: &Languages) -> String {
    let spoken = pieces.iter().map(|p| p.trim()).filter(|p| !p.is_empty());
    let joined = spoken.collect::<Vec<_>>().join(" ");
    let longer = joined.chars().count() > first.trim().chars().count();
    if longer && languages.foreign_script(&joined).is_none() {
        joined
    } else {
        first.into()
    }
}

/// The recognizer for one dictation, held to the rules above.
pub(crate) struct Careful<'a> {
    engine: &'a dyn AsrEngine,
    languages: Languages,
    foreign: AtomicBool,
}

impl<'a> Careful<'a> {
    pub fn new(engine: &'a dyn AsrEngine, languages: Languages) -> Self {
        let foreign = AtomicBool::new(false);
        Self {
            engine,
            languages,
            foreign,
        }
    }

    pub fn not_understood(&self) -> bool {
        self.foreign.load(Ordering::Relaxed)
    }

    fn rerun(&self, first: &str, samples: &[f32], rate: u32) -> Option<String> {
        let rate_hz = rate.max(1) as usize;
        if !wants_rerun(
            first,
            samples.len() as f64 / rate_hz as f64,
            &self.languages,
        ) {
            return None;
        }
        let frame = (rate_hz * FRAME_MS / 1000).max(1);
        let cuts = pause_cuts(&levels(samples, frame));
        if cuts.is_empty() {
            return None;
        }
        let mut pieces = Vec::with_capacity(cuts.len() + 1);
        let mut start = 0;
        for end in cuts.iter().map(|c| c * frame).chain([samples.len()]) {
            pieces.push(self.engine.transcribe(&samples[start..end], rate).ok()?);
            start = end;
        }
        Some(choose(first, &pieces, &self.languages))
    }
}

impl AsrEngine for Careful<'_> {
    fn name(&self) -> String {
        self.engine.name()
    }

    /// Fails on a foreign script, so neither a text nor a part of it is ever saved.
    fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
        let first = self.engine.transcribe(samples, rate)?;
        if let Some(script) = self.languages.foreign_script(&first) {
            self.foreign.store(true, Ordering::Relaxed);
            return Err(AsrError::Decode(format!("foreign script: {script}")));
        }
        Ok(self.rerun(&first, samples, rate).unwrap_or(first))
    }

    fn max_segment_seconds(&self) -> Option<f32> {
        self.engine.max_segment_seconds()
    }
}

#[cfg(test)]
mod tests;
