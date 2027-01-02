//! `asr-outcome-v1.json` is a copy of the shared contract in `contract/`.
use super::*;
use serde_json::{json, Value};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tell_core::asr::Watchdog;

const COPY: &str = include_str!("../../tests/fixtures/asr-outcome-v1.json");

fn cases(name: &str) -> Vec<Value> {
    let contract: Value = serde_json::from_str(COPY).unwrap();
    let cases = contract[name].as_array().unwrap().clone();
    assert!(!cases.is_empty(), "{name}");
    cases
}

fn languages(case: &Value) -> Languages {
    Languages::parse(case["languages"].as_str().unwrap())
}

#[test]
fn the_copy_does_not_drift_from_the_shared_contract() {
    let shared = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contract/asr-outcome-v1.json");
    let shared = std::fs::read_to_string(shared).unwrap();
    assert!(shared == COPY, "copy contract/asr-outcome-v1.json again");
}

#[test]
fn tables_and_limits_match_the_contract() {
    let contract: Value = serde_json::from_str(COPY).unwrap();
    let scripts = contract["scripts"].as_object().unwrap();
    assert_eq!(scripts.len(), SCRIPTS.len());
    for (name, ranges) in SCRIPTS {
        let ranges: Vec<_> = ranges
            .iter()
            .map(|(a, b)| format!("{a:04X}-{b:04X}"))
            .collect();
        assert_eq!(scripts[*name], json!(ranges), "{name}");
    }
    let known = contract["languages"].as_object().unwrap();
    for (code, scripts) in known {
        assert_eq!(json!(scripts_of(code).unwrap()), *scripts, "{code}");
    }
    assert!(OFFERED.iter().all(|code| known.contains_key(*code)));
    assert_eq!(
        contract["params"],
        json!({
            "min_seconds": MIN_SECONDS, "min_chars_per_second": MIN_CHARS_PER_SECOND,
            "frame_ms": FRAME_MS, "floor_quantile": FLOOR_QUANTILE, "loud_quantile": LOUD_QUANTILE,
            "margin_db": MARGIN_DB, "min_db": MIN_DB, "pause_frames": PAUSE_FRAMES,
            "min_piece_frames": MIN_PIECE_FRAMES,
        })
    );
}

#[test]
fn selection_and_foreign_scripts_match_the_contract() {
    for case in cases("selection") {
        let input = case["input"].as_str().unwrap();
        let parsed = Languages::parse(input);
        assert_eq!(json!(parsed.0), case["languages"], "{input}");
        assert_eq!(json!(parsed.scripts()), case["scripts"], "{input}");
        assert_eq!(Languages::parse(&parsed.stored()), parsed, "{input}");
    }
    for case in cases("foreign") {
        let found = languages(&case).foreign_script(case["text"].as_str().unwrap());
        assert_eq!(json!(found), case["script"], "{case}");
    }
}

#[test]
fn only_languages_tell_knows_can_be_chosen() {
    for (input, stored) in [
        ("auto", "auto"),
        (" Auto ", "auto"),
        ("de", "de"),
        ("de-DE", "de"),
        (" EN , de, en", "en,de"),
        ("de,ru", "de,ru"),
    ] {
        assert_eq!(Languages::chosen(input).unwrap().stored(), stored);
    }
    for input in ["", " ", "xx", "de,xx", "de,,en", "auto,de", "de,auto", ","] {
        assert_eq!(Languages::chosen(input), None, "{input:?}");
    }
}

#[test]
fn a_second_choice_only_ever_allows_more() {
    let choices = ["auto", "de", "de,en", "ru", "el,en", "ja", "xx"];
    let texts = ["Hallo", "Привет", "Καλημέρα", "先生", "うん"];
    for a in choices.map(Languages::parse) {
        for b in choices.map(Languages::parse) {
            let both = a.clone().with(&b);
            for text in texts {
                if a.foreign_script(text).is_none() {
                    assert_eq!(both.foreign_script(text), None, "{a:?} + {b:?}: {text}");
                }
            }
        }
    }
    assert_eq!(
        Languages::parse("de")
            .with(&Languages::parse("ru"))
            .stored(),
        "de,ru"
    );
    assert_eq!(
        Languages::parse("de").with(&Languages::default()).stored(),
        "de"
    );
}

#[test]
fn rerun_cuts_and_choice_match_the_contract() {
    for case in cases("rerun") {
        let text = case["text"].as_str().unwrap();
        let wanted = wants_rerun(text, case["seconds"].as_f64().unwrap(), &languages(&case));
        assert_eq!(json!(wanted), case["rerun"], "{}", case["why"]);
    }
    for case in cases("split") {
        let part = |p: &Value| {
            let level = p[0].as_f64().unwrap() as f32;
            vec![level; p[1].as_u64().unwrap() as usize]
        };
        let frames = case["frames"].as_array().unwrap();
        let levels: Vec<f32> = frames.iter().flat_map(part).collect();
        assert_eq!(json!(pause_cuts(&levels)), case["cuts"], "{}", case["why"]);
    }
    for case in cases("choose") {
        let pieces: Vec<String> = serde_json::from_value(case["pieces"].clone()).unwrap();
        let text = choose(case["first"].as_str().unwrap(), &pieces, &languages(&case));
        assert_eq!(json!(text), case["text"], "{case}");
    }
}

/// Answers in order and remembers how much audio it got.
struct Script {
    answers: Mutex<Vec<Result<&'static str, ()>>>,
    heard: Mutex<Vec<usize>>,
}

impl AsrEngine for Script {
    fn name(&self) -> String {
        "script".into()
    }
    fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
        self.heard.lock().unwrap().push(samples.len());
        let answer = self.answers.lock().unwrap().remove(0);
        answer
            .map(Into::into)
            .map_err(|()| AsrError::Hung("piece".into()))
    }
}

fn speech(parts: &[(f32, f32)]) -> Vec<f32> {
    let tone = |&(level, seconds): &(f32, f32)| {
        let count = (seconds * 16_000.0) as usize;
        (0..count).map(move |i| if i % 2 == 0 { level } else { -level })
    };
    parts.iter().flat_map(tone).collect()
}

fn listen(
    samples: &[f32],
    chosen: &str,
    answers: &[Result<&'static str, ()>],
) -> (Option<String>, bool, Vec<usize>) {
    let engine = Script {
        answers: Mutex::new(answers.to_vec()),
        heard: Mutex::new(Vec::new()),
    };
    let careful = Careful::new(&engine, Languages::parse(chosen));
    let text = careful.transcribe(samples, 16_000).ok();
    let foreign = careful.not_understood();
    assert!(engine.answers.lock().unwrap().is_empty(), "unused answers");
    (text, foreign, engine.heard.into_inner().unwrap())
}

#[test]
fn a_lost_sentence_comes_back_and_every_sample_is_heard_twice() {
    let clip = speech(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
    let answers = [Ok("Ich komme."), Ok("Ich komme."), Ok("Please send it.")];
    let (text, foreign, heard) = listen(&clip, "de,en", &answers);
    assert_eq!(text.as_deref(), Some("Ich komme. Please send it."));
    assert!(!foreign);
    assert_eq!(heard.len(), 3);
    assert_eq!((heard[0], heard[1] + heard[2]), (clip.len(), clip.len()));
}

#[test]
fn a_failing_or_worse_second_run_keeps_the_first_text() {
    let clip = speech(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
    for answers in [
        &[Ok("Ich komme."), Err(())][..],
        &[Ok("Ich komme."), Ok("Ich komme."), Err(())],
        &[Ok("Ich komme."), Ok("Ich"), Ok("")],
        &[Ok("Ich komme."), Ok("Ich komme."), Ok("何でしょう")],
    ] {
        let (text, foreign, _) = listen(&clip, "de,en", answers);
        assert_eq!(text.as_deref(), Some("Ich komme."), "{answers:?}");
        assert!(!foreign, "{answers:?}");
    }
}

/// As on the phone: the core's `Watchdog` around the recognizer, `Careful` around both.
#[test]
fn behind_the_watchdog_a_foreign_second_run_keeps_the_first_text() {
    let clip = speech(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
    let answers = vec![Ok("Ich komme."), Ok("Ich komme."), Ok("何でしょう")];
    let engine = Arc::new(Script {
        answers: Mutex::new(answers),
        heard: Mutex::new(Vec::new()),
    });
    let guarded = Watchdog::new(engine.clone(), Duration::from_secs(5)).without_second_pass();
    let careful = Careful::new(&guarded, Languages::parse("de,en"));
    let text = careful.transcribe(&clip, 16_000).unwrap();
    assert_eq!(text, "Ich komme.");
    assert!(!careful.not_understood());
    assert_eq!(engine.heard.lock().unwrap().len(), 3);
}

#[test]
fn one_run_is_enough_for_normal_short_fluent_silent_and_foreign_speech() {
    let paused = speech(&[(0.1, 3.0), (0.0, 0.6), (0.1, 3.0)]);
    let normal = "Das ist ein ganz normaler Satz, und er hat wirklich genug Text.";
    for (clip, says) in [
        (paused.clone(), normal),
        (speech(&[(0.1, 1.5), (0.0, 0.6), (0.1, 1.5)]), "Ja."),
        (speech(&[(0.1, 6.0)]), "Ja."),
        (speech(&[(0.0, 6.0)]), ""),
    ] {
        let (text, _, heard) = listen(&clip, "de", &[Ok(says)]);
        assert_eq!((text.as_deref(), heard.len()), (Some(says), 1));
    }
    let (text, foreign, heard) = listen(&paused, "de", &[Ok("うん。")]);
    assert_eq!((text, foreign, heard.len()), (None, true, 1));
    let (text, foreign, _) = listen(&paused, "de", &[Err(())]);
    assert_eq!(
        (text, foreign),
        (None, false),
        "a failure is no foreign script"
    );
}
