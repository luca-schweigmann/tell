//! Nachbearbeitung wie in Tell macOS zusammengesetzt: `LocalPostprocess` (Aliase → Füllwörter → Schleifen → Kontext →
//! Snapping) und danach die Snippet-Ersetzung auf dem fertigen Text (`DictationPipeline.swift`: erst Form, dann Auslöser →
//! Text). Die Form je Ziel-App (Kontext-Chamäleon) und die Cursor-Anpassung gibt es auf Linux/Windows noch nicht.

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
    match style {
        PostprocessStyle::Raw => Finished { text: raw.trim().to_string(), snapped: Vec::new(), loops: 0, snippet_hits: Vec::new() },
        PostprocessStyle::Light => {
            let r = postprocess::run_light(raw, &glossary.terms, &glossary.aliases, screen_terms);
            let e = snippets::expand(&r.text, snippets, fill);
            Finished { text: e.text, snapped: r.snapped, loops: 0, snippet_hits: e.hits }
        }
        PostprocessStyle::Auto => {
            let r = postprocess::run(raw, &glossary.terms, &glossary.aliases, screen_terms);
            let e = snippets::expand(&r.text, snippets, fill);
            Finished { text: e.text, snapped: r.snapped, loops: r.loops, snippet_hits: e.hits }
        }
    }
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
}
