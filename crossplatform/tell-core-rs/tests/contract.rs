//! Verhaltensvertrag mit dem Swift-Kern: `contract/learning-vectors.json` und `contract/postprocess-vectors.json`.
//! Swift liest dieselben Dateien in `TellCore/Tests/TellCoreTests/ContractTextTests.swift`.

use serde::Deserialize;
use std::collections::BTreeMap;
use tell_core::glossary::{GlossaryStore, Learned};
use tell_core::{learning, postprocess};

fn load<T: serde::de::DeserializeOwned>(name: &str) -> T {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contract").join(name);
    let data = std::fs::read(&path).unwrap_or_else(|e| panic!("{} fehlt: {e}", path.display()));
    serde_json::from_slice(&data).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn check(kind: &str, total: usize, bad: Vec<String>) {
    assert!(total > 0, "{kind}: keine Fälle");
    assert!(bad.is_empty(), "{kind}: {} von {total} Fällen weichen ab:\n{}", bad.len(), bad.join("\n"));
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Learning {
    format: String,
    version: u32,
    extract: Vec<Extract>,
    changed_words: Vec<Changed>,
    learn_strength: Vec<Strength>,
    store: Vec<Store>,
}

#[derive(Deserialize, Debug, PartialEq)]
struct Pair {
    heard: String,
    canonical: String,
    strong: bool,
}

#[derive(Deserialize)]
struct Extract {
    name: String,
    raw: String,
    corrected: String,
    expected: Vec<Pair>,
}

#[derive(Deserialize)]
struct Changed {
    name: String,
    polished: String,
    corrected: String,
    expected: Vec<String>,
}

#[derive(Deserialize)]
struct Strength {
    heard: String,
    fixed: String,
    expected: Option<bool>,
}

#[derive(Deserialize)]
struct Store {
    name: String,
    steps: Vec<Step>,
    terms: Vec<String>,
    aliases: BTreeMap<String, String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
enum Step {
    AddTerm(String),
    Learn(Vec<(String, String)>),
    Correct(Correction),
    /// „Rückgängig“ für alles, was der letzte Lernschritt gemeldet hat
    UnlearnLast(bool),
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Correction {
    raw: String,
    polished: String,
    corrected: String,
    #[serde(default)]
    only_user_changes: bool,
}

fn learning_vectors() -> Learning {
    let v: Learning = load("learning-vectors.json");
    assert_eq!((v.format.as_str(), v.version), ("tell-learning-vectors", 1));
    v
}

#[test]
fn learning_extract_changed_words_and_strength() {
    let v = learning_vectors();
    let mut bad = vec![];
    for c in &v.extract {
        let got: Vec<Pair> = learning::extract(&c.raw, &c.corrected)
            .into_iter()
            .map(|m| Pair { heard: m.heard, canonical: m.canonical, strong: m.strong })
            .collect();
        if got != c.expected {
            bad.push(format!("{}: {got:?} statt {:?}", c.name, c.expected));
        }
    }
    check("extract", v.extract.len(), bad);

    let mut bad = vec![];
    for c in &v.changed_words {
        let mut got: Vec<String> = learning::changed_words(&c.polished, &c.corrected).into_iter().collect();
        got.sort();
        if got != c.expected {
            bad.push(format!("{}: {got:?} statt {:?}", c.name, c.expected));
        }
    }
    check("changedWords", v.changed_words.len(), bad);

    let mut bad = vec![];
    for c in &v.learn_strength {
        let got = learning::learn_strength(&c.heard, &c.fixed);
        if got != c.expected {
            bad.push(format!("„{}“ → „{}“: {got:?} statt {:?}", c.heard, c.fixed, c.expected));
        }
    }
    check("learnStrength", v.learn_strength.len(), bad);
}

#[test]
fn learning_store_sequences() {
    let v = learning_vectors();
    let mut bad = vec![];
    for c in &v.store {
        let dir = tempfile::tempdir().unwrap();
        let store = GlossaryStore::at_home(dir.path());
        let mut last: Vec<Learned> = vec![];
        for step in &c.steps {
            match step {
                Step::AddTerm(term) => assert!(store.add_term(term), "{}", c.name),
                Step::Learn(pairs) => last = store.learn(pairs),
                Step::Correct(x) => last = store.learn_correction(&x.raw, &x.polished, &x.corrected, x.only_user_changes),
                Step::UnlearnLast(yes) => {
                    assert!(yes, "{}", c.name);
                    store.unlearn(&last);
                }
            }
        }
        let got = store.load();
        if got.terms != c.terms || got.aliases != c.aliases {
            bad.push(format!("{}: {got:?} statt {:?} {:?}", c.name, c.terms, c.aliases));
        }
    }
    check("store", v.store.len(), bad);
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Postprocess {
    format: String,
    version: u32,
    cases: Vec<PostprocessCase>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PostprocessCase {
    name: String,
    text: String,
    terms: Vec<String>,
    aliases: BTreeMap<String, String>,
    screen: Vec<String>,
    expected: String,
}

#[test]
fn postprocess_end_to_end() {
    let v: Postprocess = load("postprocess-vectors.json");
    assert_eq!((v.format.as_str(), v.version), ("tell-postprocess-vectors", 1));
    let mut bad = vec![];
    for c in &v.cases {
        let got = postprocess::process(&c.text, &c.terms, &c.aliases, &c.screen);
        if got != c.expected {
            bad.push(format!("{}: „{}“ → „{got}“ statt „{}“", c.name, c.text, c.expected));
        }
    }
    check("postprocess", v.cases.len(), bad);
}
