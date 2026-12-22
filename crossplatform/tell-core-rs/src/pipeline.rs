//! Nachbearbeitung wie in Tell macOS zusammengesetzt: `LocalPostprocess` (Aliase → Füllwörter → Schleifen → Kontext →
//! Snapping) und danach die Snippet-Ersetzung auf dem fertigen Text (`DictationPipeline.swift`: erst Form, dann Auslöser →
//! Text). Dazu Selbstkorrektur, Profil-Füllwörter und die Form je Ziel-App (Kontext-Chamäleon) über `FinishOptions`.

use crate::context::{self, StyleProfile};
use crate::glossary::GlossaryData;
use crate::postprocess;
use crate::snippets::{self, Hit, Snippet};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PostprocessStyle {
    /// Volle lokale Nachbearbeitung (Aliase, Zögerlaute, Schleifen, Kontext, Begriffs-Snapping, Snippets)
    #[default]
    Auto,
    /// Behält Füllwörter und Wiederholungen, wendet aber Aliase, Begriffs-Snapping und Snippets an
    Light,
    /// Wörtlich: liefert den erkannten Rohtext unverändert (nur äußere Leerzeichen weg)
    Raw,
}

impl PostprocessStyle {
    pub fn parse(s: &str) -> Self {
        match s.trim().to_ascii_lowercase().as_str() {
            "light" => Self::Light,
            "raw" => Self::Raw,
            _ => Self::Auto,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Light => "light",
            Self::Raw => "raw",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finished {
    pub text: String,
    pub snapped: Vec<String>,
    pub loops: usize,
    pub snippet_hits: Vec<Hit>,
    /// Text vor der Snippet-Ersetzung, nur wenn ein Snippet griff (für „Wörtlich“ im Verlauf)
    pub literal: Option<String>,
}

pub fn finish(raw: &str, glossary: &GlossaryData, snippets: &[Snippet], screen_terms: &[String], fill: &dyn Fn(&str) -> String) -> Finished {
    finish_with_style(raw, glossary, snippets, screen_terms, fill, PostprocessStyle::Auto)
}

pub fn finish_with_style(
    raw: &str,
    glossary: &GlossaryData,
    snippets: &[Snippet],
    screen_terms: &[String],
    fill: &dyn Fn(&str) -> String,
    style: PostprocessStyle,
) -> Finished {
    finish_with(raw, glossary, snippets, screen_terms, fill, &FinishOptions { style, ..FinishOptions::default() })
}

/// Wie ein Diktat nachbearbeitet wird: Stil, Selbstkorrektur, Füllwörter des Profils und Form der Ziel-App
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct FinishOptions {
    pub style: PostprocessStyle,
    /// „X, äh nein, Y“ auflösen (nur `Auto`)
    pub self_correction: bool,
    /// Form der Ziel-App (nicht bei `Raw`)
    pub form: StyleProfile,
    /// zusätzliche Füllwörter des Profils (nur `Auto`)
    pub fillers: Vec<String>,
}

pub fn finish_with(raw: &str, glossary: &GlossaryData, snippets: &[Snippet], screen_terms: &[String], fill: &dyn Fn(&str) -> String, o: &FinishOptions) -> Finished {
    let (text, snapped, loops) = match o.style {
        PostprocessStyle::Raw => return Finished { text: raw.trim().to_string(), snapped: Vec::new(), loops: 0, snippet_hits: Vec::new(), literal: None },
        PostprocessStyle::Light => {
            let r = postprocess::run_light(raw, &glossary.terms, &glossary.aliases, screen_terms);
            (r.text, r.snapped, 0)
        }
        PostprocessStyle::Auto => {
            let corrected = if o.self_correction { postprocess::self_correct(raw, &glossary.terms) } else { None };
            let r = postprocess::run(corrected.as_deref().unwrap_or(raw), &glossary.terms, &glossary.aliases, screen_terms);
            (postprocess::strip_words(&r.text, &o.fillers), r.snapped, r.loops)
        }
    };
    // Erst die Form, dann Auslöser → Text (`DictationPipeline.swift`): ein Snippet-Text bleibt, wie er ist
    let formed = context::chameleon(&text, o.form);
    let e = snippets::expand(&formed, snippets, fill);
    let literal = (!e.hits.is_empty()).then_some(formed);
    Finished { text: e.text, snapped, loops, snippet_hits: e.hits, literal }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    #[test]
    fn styles_auto_light_and_raw_behave_distinctly() {
        let mut aliases = BTreeMap::new();
        aliases.insert("moritz".into(), "Mauritz".into());
        let glossary = GlossaryData { terms: vec!["Mauritz".into()], aliases };
        let raw = "  Ähm, hallo moritz, bitte. Bitte. Bitte. Bitte  ";
        let fill = |s: &str| s.to_string();

        let auto = finish_with_style(raw, &glossary, &[], &[], &fill, PostprocessStyle::Auto);
        assert!(!auto.text.contains("Ähm"), "auto entfernt Zögerlaute: {}", auto.text);
        assert!(auto.text.contains("Mauritz"), "auto wendet Aliase an: {}", auto.text);
        assert_eq!(auto.loops, 1, "auto kürzt Stotter-Schleifen");

        let light = finish_with_style(raw, &glossary, &[], &[], &fill, PostprocessStyle::Light);
        assert!(light.text.contains("Ähm"), "light behält Füllwörter: {}", light.text);
        assert!(light.text.contains("Mauritz"), "light wendet Aliase an: {}", light.text);
        assert_eq!(light.loops, 0, "light löscht keine Wiederholungen");

        let verbatim = finish_with_style(raw, &glossary, &[], &[], &fill, PostprocessStyle::Raw);
        assert_eq!(verbatim.text, raw.trim(), "raw liefert Rohtext unverändert");
    }

    #[test]
    fn options_add_self_correction_profile_fillers_and_app_form() {
        let glossary = GlossaryData::default();
        let fill = |s: &str| s.to_string();
        let o = FinishOptions { style: PostprocessStyle::Auto, self_correction: true, form: StyleProfile::Chat, fillers: vec!["halt".into()] };
        let f = finish_with("Wir treffen uns halt um 14 Uhr, äh nein, um 15 Uhr.", &glossary, &[], &[], &fill, &o);
        assert_eq!(f.text, "Wir treffen uns um 15 Uhr");
        let off = FinishOptions { self_correction: false, form: StyleProfile::Standard, ..o.clone() };
        let f = finish_with("Um 14 Uhr, nein, um 15 Uhr.", &glossary, &[], &[], &fill, &off);
        assert!(f.text.contains("14 Uhr"), "ohne Selbstkorrektur bleibt alles stehen: {}", f.text);
        let raw = FinishOptions { style: PostprocessStyle::Raw, ..o };
        assert_eq!(finish_with(" halt so. ", &glossary, &[], &[], &fill, &raw).text, "halt so.");
        let sig = crate::snippets::Snippet { deleted: false, device: "d".into(), id: "s".into(), rev: 1, text: "Viele Grüße, Luca".into(), trigger: "meine Signatur".into(), updated: 1.0 };
        let f = finish_with("Danke, meine Signatur", &glossary, &[sig], &[], &fill, &FinishOptions::default());
        assert_eq!(f.text, "Danke, Viele Grüße, Luca");
        assert_eq!(f.literal.as_deref(), Some("Danke, meine Signatur"), "„Wörtlich“ kennt den gesprochenen Text");
    }
}
