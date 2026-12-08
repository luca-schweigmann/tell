//! Nachbearbeitung wie in Tell macOS zusammengesetzt: `LocalPostprocess` (Aliase → Füllwörter → Schleifen → Kontext →
//! Snapping) und danach die Snippet-Ersetzung auf dem fertigen Text (`DictationPipeline.swift`: erst Form, dann Auslöser →
//! Text). Die Form je Ziel-App (Kontext-Chamäleon) und die Cursor-Anpassung gibt es auf Linux/Windows noch nicht.

use crate::glossary::GlossaryData;
use crate::postprocess;
use crate::snippets::{self, Hit, Snippet};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finished {
    pub text: String,
    pub snapped: Vec<String>,
    pub loops: usize,
    pub snippet_hits: Vec<Hit>,
}

pub fn finish(raw: &str, glossary: &GlossaryData, snippets: &[Snippet], screen_terms: &[String], fill: &dyn Fn(&str) -> String) -> Finished {
    let r = postprocess::run(raw, &glossary.terms, &glossary.aliases, screen_terms);
    let e = snippets::expand(&r.text, snippets, fill);
    Finished { text: e.text, snapped: r.snapped, loops: r.loops, snippet_hits: e.hits }
}
