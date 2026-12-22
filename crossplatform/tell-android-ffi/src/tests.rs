use super::*;
use tell_core::asr::MockAsr;
use tempfile::{tempdir, TempDir};

fn fixture() -> (TempDir, Tell) {
    let dir = tempdir().unwrap();
    let tell = Tell::open(dir.path()).unwrap();
    (dir, tell)
}

fn command(tell: &mut Tell, args: Value) -> Result<Value> {
    tell.request(serde_json::from_value(args).unwrap(), |_| {
        panic!("unexpected ASR")
    })
}

fn record(tell: &mut Tell) -> String {
    let id = command(tell, json!({"op":"begin"})).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    tell.append(&id, &[2500; 16000]).unwrap();
    let sealed = command(tell, json!({"op":"seal","id":id,"interrupted":false})).unwrap();
    assert_eq!(sealed["id"], id);
    id
}

fn decode(tell: &mut Tell, id: &str, asr: &dyn AsrEngine, clean: bool) -> Result<Value> {
    tell.request(
        Request::Decode {
            id: id.into(),
            clean,
        },
        |_| Ok(asr),
    )
}

fn library(tell: &mut Tell) -> Value {
    command(tell, json!({"op":"library"})).unwrap()
}

#[test]
fn round_trip_persists_before_return_and_does_not_repeat() {
    let (dir, mut tell) = fixture();
    let asr = MockAsr::text("Ähm, hallo Welt.");
    let id = record(&mut tell);
    let decoded = decode(&mut tell, &id, &asr, true).unwrap();
    assert!(!decoded["text"].as_str().unwrap().contains("Ähm"));
    let mut reopened = Tell::open(dir.path()).unwrap();
    let snapshot = library(&mut reopened);
    assert_eq!(snapshot["entries"], json!([decoded]));
    assert_eq!(snapshot["pending"], json!([]));
    assert_eq!(decode(&mut reopened, &id, &asr, true), Err("session"));
    assert_eq!(asr.calls(), vec![16000]);
}

#[test]
fn light_style_keeps_fillers_and_expands_snippets() {
    let (_dir, mut tell) = fixture();
    command(
        &mut tell,
        json!({"op":"saveSnippet","trigger":"kurzform","text":"Bis morgen"}),
    )
    .unwrap();
    let id = record(&mut tell);
    let result = decode(&mut tell, &id, &MockAsr::text("Ähm, kurzform."), false).unwrap();
    assert_eq!(result["text"], "Ähm, Bis morgen.");
    let snippet = library(&mut tell)["snippets"][0].clone();
    command(&mut tell, json!({"op":"removeSnippet","id":snippet["id"]})).unwrap();
    assert_eq!(library(&mut tell)["snippets"], json!([]));
}

#[test]
fn correction_counts_utf16_and_teaches_only_the_tapped_word() {
    let (dir, mut tell) = fixture();
    let id = record(&mut tell);
    decode(&mut tell, &id, &MockAsr::text("🎙 moritz, moritz!"), false).unwrap();
    let edit =
        json!({"op":"correct","id":id,"offset":11,"original":"moritz","replacement":"Mauritz"});
    command(&mut tell, edit.clone()).unwrap();
    let mut reopened = Tell::open(dir.path()).unwrap();
    let snapshot = library(&mut reopened);
    assert_eq!(snapshot["entries"][0]["text"], "🎙 moritz, Mauritz!");
    assert_eq!(snapshot["words"], json!(["Mauritz"]));
    assert_eq!(command(&mut reopened, edit), Err("changed"));
    let next = record(&mut reopened);
    let result = decode(&mut reopened, &next, &MockAsr::text("Hallo moritz."), true).unwrap();
    assert_eq!(result["text"], "Hallo Mauritz.");
    command(&mut reopened, json!({"op":"removeWord","word":"Mauritz"})).unwrap();
    assert_eq!(library(&mut reopened)["aliases"], json!({}));
}

#[test]
fn corrupt_or_stale_requests_do_not_mutate_files() {
    let (_dir, mut tell) = fixture();
    let id = record(&mut tell);
    decode(&mut tell, &id, &MockAsr::text("Hallo Köln!"), true).unwrap();
    for (key, offset, original, replacement) in [
        ("../rec-x", 0, "Hallo", "Huhu"),
        (&id, 0, "Hall", "Huhu"),
        (&id, 6, "Köln", "   "),
        (&id, 6, "Köln", "Neue\nZeile"),
        (&id, 8, "Köln", "Bonn"),
    ] {
        assert!(command(&mut tell, json!({"op":"correct","id":key,"offset":offset,"original":original,"replacement":replacement})).is_err());
    }
    let snapshot = library(&mut tell);
    assert_eq!(snapshot["words"], json!([]));
    assert_eq!(snapshot["entries"][0]["text"], "Hallo Köln!");
    assert!(serde_json::from_str::<Request>(r#"{"op":"begin","text":"no"}"#).is_err());
}

#[test]
fn lost_session_can_be_recovered_after_process_restart() {
    let (dir, mut tell) = fixture();
    let id = command(&mut tell, json!({"op":"begin"})).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    tell.append(&id, &[2200; 16000]).unwrap();
    drop(tell);
    let mut reopened = Tell::open(dir.path()).unwrap();
    assert_eq!(library(&mut reopened)["pending"][0]["id"], id);
    let result = decode(&mut reopened, &id, &MockAsr::text("Gerettet."), true).unwrap();
    assert_eq!(result["text"], "Gerettet.");
}

#[test]
fn model_failure_and_empty_audio_leave_the_recording_for_retry() {
    let (_dir, mut tell) = fixture();
    let id = record(&mut tell);
    let request = Request::Decode {
        id: id.clone(),
        clean: true,
    };
    assert_eq!(tell.request(request, |_| Err("model")), Err("model"));
    assert_eq!(
        decode(&mut tell, &id, &MockAsr::failing("offline"), true),
        Err("asr")
    );
    assert_eq!(
        decode(&mut tell, &id, &MockAsr::text(""), true),
        Err("empty")
    );
    let snapshot = library(&mut tell);
    assert_eq!(snapshot["pending"][0]["id"], id);
    assert_eq!(snapshot["entries"], json!([]));
    assert_eq!(
        decode(&mut tell, &id, &MockAsr::text("Hallo."), true).unwrap()["text"],
        "Hallo."
    );
}

#[test]
fn a_stalled_decoder_leaves_the_original_audio_for_explicit_retry() {
    use tell_core::asr::AsrError;

    struct TimedOut;
    impl AsrEngine for TimedOut {
        fn name(&self) -> String {
            "timeout".into()
        }

        fn transcribe(&self, _: &[f32], _: u32) -> std::result::Result<String, AsrError> {
            Err(AsrError::Hung("timeout".into()))
        }
    }

    let (dir, mut tell) = fixture();
    let id = record(&mut tell);
    assert_eq!(decode(&mut tell, &id, &TimedOut, true), Err("asr"));
    drop(tell);
    let mut reopened = Tell::open(dir.path()).unwrap();
    let pending = reopened.recordings.pending();
    assert!(pending[0].quarantined);
    assert_eq!(library(&mut reopened)["pending"][0]["id"], id);
    let engine = MockAsr::text("Vollständig.");
    let result = decode(&mut reopened, &id, &engine, true).unwrap();
    assert_eq!(result["text"], "Vollständig.");
    assert_eq!(engine.calls(), vec![16000]);
    assert!(reopened.recordings.pending().is_empty());
}

#[test]
fn failed_glossary_write_rolls_back_the_tapped_occurrence() {
    let (_dir, mut tell) = fixture();
    let id = record(&mut tell);
    let original = decode(&mut tell, &id, &MockAsr::text("Im Park."), true).unwrap();
    // A directory at the dictionary path prevents the atomic rename on every host.
    fs::create_dir(tell.glossary.path()).unwrap();
    let edit = json!({"op":"correct","id":id,"offset":3,"original":"Park","replacement":"Garten"});
    assert_eq!(command(&mut tell, edit), Err("storage"));
    let after = library(&mut tell);
    assert_eq!(after["entries"][0], original);
    assert_eq!(after["words"], json!([]));
}

#[test]
fn wrong_writer_cannot_stop_or_overwrite_another_recording() {
    let (_dir, mut tell) = fixture();
    let id = command(&mut tell, json!({"op":"begin"})).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(command(&mut tell, json!({"op":"begin"})), Err("busy"));
    assert_eq!(tell.append("other", &[5]), Err("session"));
    assert_eq!(
        command(
            &mut tell,
            json!({"op":"seal","id":"other","interrupted":false})
        ),
        Err("session")
    );
    tell.append(&id, &[3000; 16000]).unwrap();
    let result = command(&mut tell, json!({"op":"seal","id":id,"interrupted":true})).unwrap();
    assert!(result["id"].as_str().unwrap().ends_with("-teil"));
    assert_eq!(library(&mut tell)["pending"][0]["seconds"], 1.0);
    assert_eq!(tell.append(&id, &[5]), Err("session"));
}

#[test]
fn words_round_trip_without_silently_accepting_duplicates() {
    let (_dir, mut tell) = fixture();
    let word = json!({"op":"addWord","word":"Übermorgen"});
    command(&mut tell, word.clone()).unwrap();
    assert_eq!(command(&mut tell, word), Err("word"));
    assert_eq!(library(&mut tell)["words"], json!(["Übermorgen"]));
    command(&mut tell, json!({"op":"removeWord","word":"Übermorgen"})).unwrap();
    assert_eq!(library(&mut tell)["words"], json!([]));
}

#[test]
fn empty_input_releases_the_recorder_for_the_next_dictation() {
    let (_dir, mut tell) = fixture();
    let begin = command(&mut tell, json!({"op": "begin"})).unwrap();
    let empty = json!({"op": "seal", "id": begin["id"], "interrupted": true});
    assert_eq!(command(&mut tell, empty), Err("empty"));
    assert_eq!(library(&mut tell)["pending"], json!([]));
    let next = record(&mut tell);
    assert_eq!(library(&mut tell)["pending"][0]["id"], next);
}

#[test]
fn recovery_respects_a_live_writers_file_lock() {
    let (dir, mut writer) = fixture();
    let id = command(&mut writer, json!({"op": "begin"})).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    writer.append(&id, &[1000; 3200]).unwrap();
    let mut other = Tell::open(dir.path()).unwrap();
    assert_eq!(library(&mut other)["pending"], json!([]));
    writer.append(&id, &[1500; 12800]).unwrap();
    let seal = json!({"op": "seal", "id": id, "interrupted": false});
    command(&mut writer, seal).unwrap();
    assert_eq!(library(&mut other)["pending"][0]["seconds"], 1.0);
}

#[test]
fn twenty_minutes_are_saved_and_every_sample_reaches_the_segmented_decoder() {
    let (dir, mut tell) = fixture();
    let id = command(&mut tell, json!({"op": "begin"})).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned();
    const SAMPLES: usize = 20 * 60 * 16_000;
    for _ in 0..SAMPLES / 320 {
        tell.append(&id, &[900; 320]).unwrap();
    }
    command(
        &mut tell,
        json!({"op": "seal", "id": id, "interrupted": false}),
    )
    .unwrap();
    let mut restarted = Tell::open(dir.path()).unwrap();
    assert_eq!(library(&mut restarted)["pending"][0]["seconds"], 1200.0);
    let decoder = MockAsr::text("Ein Abschnitt.").with_max_segment(30.0);
    let result = decode(&mut restarted, &id, &decoder, false).unwrap();
    let calls = decoder.calls();
    assert!(calls.len() >= 40);
    assert!(calls.iter().all(|&n| n <= 30 * 16_000));
    assert_eq!(calls.iter().sum::<usize>(), SAMPLES);
    assert_eq!(
        result["text"]
            .as_str()
            .unwrap()
            .matches("Abschnitt")
            .count(),
        calls.len()
    );
    assert_eq!(library(&mut restarted)["entries"], json!([result]));
}

mod meetings;
mod runtime;
