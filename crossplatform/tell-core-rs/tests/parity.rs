//! Parität mit dem Swift-Kern: Fälle aus `TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json`
//! (eingefroren aus dem Python-Daemon von Tell ≤ 5.0), per relativem Pfad geladen, nicht kopiert.

use serde_json::Value;
use std::collections::BTreeMap;
use std::path::PathBuf;
use tell_core::{context, learning, postprocess, term_snapper};

fn fixture() -> Vec<Value> {
    let p = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../TellCore/Tests/TellCoreTests/Fixtures/postprocess_parity.json");
    let data = std::fs::read(&p).unwrap_or_else(|e| panic!("Fixture {} fehlt: {e}", p.display()));
    serde_json::from_slice(&data).expect("Fixture-JSON")
}

fn strings(v: &Value, key: &str) -> Vec<String> {
    v.get(key).and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).map(str::to_string).collect()).unwrap_or_default()
}

fn aliases(v: &Value) -> BTreeMap<String, String> {
    v.get("aliases")
        .and_then(Value::as_object)
        .map(|o| o.iter().filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string()))).collect())
        .unwrap_or_default()
}

fn text(v: &Value) -> String {
    v.get("text").and_then(Value::as_str).unwrap_or("").to_string()
}

fn expected(v: &Value) -> String {
    v.get("expected").and_then(Value::as_str).unwrap_or("").to_string()
}

/// (Anzahl, Abweichungen) je Fall-Typ
fn run(kind: &str, f: impl Fn(&Value) -> Option<String>) -> (usize, Vec<String>) {
    let mut total = 0;
    let mut bad = Vec::new();
    for c in fixture().iter().filter(|c| c["fn"] == kind) {
        total += 1;
        if let Some(msg) = f(c) {
            bad.push(msg);
        }
    }
    (total, bad)
}

fn report(kind: &str, total: usize, bad: &[String], max_bad: usize) {
    println!("PARITÄT {kind}: {}/{} grün", total - bad.len(), total);
    for b in bad {
        println!("  Abweichung: {b}");
    }
    assert!(bad.len() <= max_bad, "{kind}: {} Abweichungen (erlaubt {max_bad}): {}", bad.len(), bad.join(" · "));
}

#[test]
fn fixture_is_there() {
    let cases = fixture();
    assert!(cases.len() >= 300, "{} Fälle", cases.len());
    for kind in ["snap", "disambiguate", "loops", "full", "learn"] {
        assert!(cases.iter().any(|c| c["fn"] == kind), "{kind}");
    }
}

#[test]
fn snap_terms_matches_python() {
    let (total, bad) = run("snap", |c| {
        let got = term_snapper::snap(&text(c), &strings(c, "terms"), &strings(c, "screen")).text;
        (got != expected(c)).then(|| format!("„{}“ → „{got}“ statt „{}“", text(c), expected(c)))
    });
    report("snap", total, &bad, 0);
}

#[test]
fn disambiguation_matches_python() {
    // Die fünf rein privaten Altregeln (POINT-Kurs, Führungszeit/EA, Ben, Frida) wurden bewusst aus der
    // öffentlichen Cross-Platform-Binary entfernt; alle 62 allgemeinen Fälle müssen exakt übereinstimmen.
    let private_removed = ["Bulletproof Bag", "Verfügungszeit", "EEAs", "Bennett", "Frieda"];
    let (total, bad) = run("disambiguate", |c| {
        let input = text(c);
        if private_removed.iter().any(|needle| input.contains(needle)) {
            return None;
        }
        let got = context::apply(&input, &strings(c, "screen")).text;
        (got != expected(c)).then(|| format!("„{input}“ → „{got}“ statt „{}“", expected(c)))
    });
    report("disambiguate", total, &bad, 0);

    // Regressionsschutz: keine privaten POINT-/Namen-Regeln in öffentlichen Builds
    assert_eq!(context::apply_text("Point Cloud testen"), "Point Cloud testen");
    assert_eq!(context::apply_text("Frieda Agent antwortet"), "Frieda Agent antwortet");
}

#[test]
fn repetition_loops_match_python() {
    let (total, bad) = run("loops", |c| {
        let got = postprocess::collapse_loops(&text(c)).0;
        (got != expected(c)).then(|| format!("„{}“ → „{got}“ statt „{}“", text(c), expected(c)))
    });
    report("loops", total, &bad, 0);
}

#[test]
fn raw_mode_end_to_end_matches_python() {
    let (total, bad) = run("full", |c| {
        let process = |screen: &[String]| postprocess::process(&text(c), &strings(c, "terms"), &aliases(c), screen);
        let got = process(&strings(c, "screen"));
        // Wie in Swift: Mit Bildschirmbeleg gilt die korrigierte Erwartung, ohne Beleg weiterhin die alte.
        let want = match c["expectedWithEvidence"].as_str() {
            Some(with_evidence) => {
                assert_eq!(process(&[]), expected(c));
                with_evidence.to_string()
            }
            None => expected(c),
        };
        (got != want).then(|| format!("„{}“ → „{got}“ statt „{want}“", text(c)))
    });
    report("full", total, &bad, 0);
}

#[test]
fn correction_extract_matches_python() {
    let (total, bad) = run("learn", |c| {
        let want: Vec<learning::Mapping> = c["expected"]
            .as_array()
            .map(|a| {
                a.iter()
                    .map(|m| learning::Mapping {
                        heard: m["heard"].as_str().unwrap_or("").to_string(),
                        canonical: m["canonical"].as_str().unwrap_or("").to_string(),
                        strong: m["strong"].as_bool().unwrap_or(false),
                    })
                    .collect()
            })
            .unwrap_or_default();
        let raw = c["raw"].as_str().unwrap_or("");
        let got = learning::extract(raw, c["corrected"].as_str().unwrap_or(""));
        (got != want).then(|| format!("„{raw}“ → {got:?} statt {want:?}"))
    });
    report("learn", total, &bad, 0);
}
