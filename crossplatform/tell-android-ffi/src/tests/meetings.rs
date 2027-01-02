use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};
use tell_core::asr::AsrError;

fn start(tell: &mut Tell) -> String {
    command(
        tell,
        json!({"op":"meetingStart","title":"Planung","consent":"verbal"}),
    )
    .unwrap()["id"]
        .as_str()
        .unwrap()
        .to_owned()
}

fn run(tell: &mut Tell, id: &str, op: &str) -> Result<Value> {
    command(tell, json!({"op":op,"id":id}))
}

fn transcribe(tell: &mut Tell, id: &str, engine: &dyn AsrEngine) -> Result<Value> {
    let request = serde_json::from_value(json!({"op":"meetingTranscribe","id":id})).unwrap();
    let expected = tell.home.join("parakeet");
    tell.request(request, |dir| {
        assert_eq!(dir, expected);
        Ok(engine)
    })
}

#[test]
fn crash_recovery_preserves_even_a_short_tail_and_sample_clock() {
    const CHILD: &str = "TELL_MEETING_CRASH_FIXTURE";
    if let Some(dir) = std::env::var_os(CHILD) {
        let mut writer = Tell::open(Path::new(&dir)).unwrap();
        let id = start(&mut writer);
        writer.append(&id, &[2700; 16000]).unwrap();
        command(
            &mut writer,
            json!({"op":"meetingMark","id":id,"text":"Wichtig"}),
        )
        .unwrap();
        writer.append(&id, &[-1234; 320]).unwrap();
        // Leave the active capture without unwinding Rust destructors.
        std::process::exit(0);
    }
    let dir = tempdir().unwrap();
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "tests::meetings::crash_recovery_preserves_even_a_short_tail_and_sample_clock",
        ])
        .env(CHILD, dir.path())
        .output()
        .unwrap();
    assert!(
        child.status.success(),
        "{}",
        String::from_utf8_lossy(&child.stderr)
    );
    let mut tell = Tell::open(dir.path()).unwrap();
    let list = command(&mut tell, json!({"op":"meetingList"})).unwrap();
    let first = &list["meetings"][0];
    assert_eq!(first["status"], "interrupted");
    assert_eq!(first["local_only"], true);
    assert_eq!(first["duration_sec"], 1.02);
    assert!(first.get("segments").is_none());
    let id = first["id"].as_str().unwrap();
    let resumed = run(&mut tell, id, "meetingResume").unwrap();
    assert_eq!(
        resumed["markers"],
        json!([{"kind":"highlight","t":1.0,"detail":"Wichtig"}])
    );
    tell.append(id, &[1500; 15680]).unwrap();
    let stopped = run(&mut tell, id, "meetingStop").unwrap();
    assert_eq!(stopped["duration_sec"], 2.0);
    let pcm = fs::read(dir.path().join(format!("data/meetings/{id}.pcm"))).unwrap();
    let expected: Vec<_> = [vec![2700i16; 16000], vec![-1234; 320], vec![1500; 15680]]
        .into_iter()
        .flatten()
        .flat_map(i16::to_le_bytes)
        .collect();
    assert_eq!(pcm, expected);
    let mock = MockAsr::text("Vollständig.");
    let completed = transcribe(&mut tell, id, &mock).unwrap();
    assert_eq!(completed["segments"][0]["text"], "Vollständig.");
    assert_eq!(mock.calls(), [32000]);
    let mut fresh = Tell::open(dir.path()).unwrap();
    assert_eq!(run(&mut fresh, id, "meetingTranscribe").unwrap(), completed);
    assert_eq!(run(&mut fresh, id, "meetingDetail").unwrap(), completed);
    assert_eq!(library(&mut fresh)["entries"], json!([]));
    assert_eq!(library(&mut fresh)["pending"], json!([]));
}

#[test]
fn pause_resume_stop_preserves_markers_and_excludes_other_writers() {
    let (dir, mut tell) = fixture();
    let id = start(&mut tell);
    let mut other = Tell::open(dir.path()).unwrap();
    assert_eq!(run(&mut other, &id, "meetingResume"), Err("busy"));
    assert_eq!(run(&mut other, &id, "meetingStop"), Err("busy"));
    assert_eq!(run(&mut other, &id, "meetingDelete"), Err("busy"));
    assert_eq!(run(&mut other, &id, "meetingTranscribe"), Err("busy"));
    assert_eq!(command(&mut tell, json!({"op":"begin"})), Err("busy"));
    assert_eq!(
        command(&mut tell, json!({"op":"seal","id":id,"interrupted":false})),
        Err("session")
    );
    assert_eq!(tell.append("other", &[900; 320]), Err("session"));
    tell.append(&id, &[2500; 8000]).unwrap();
    assert_eq!(
        run(&mut tell, &id, "meetingPause").unwrap()["status"],
        "paused"
    );
    assert_eq!(tell.append(&id, &[900; 320]), Err("session"));
    run(&mut other, &id, "meetingResume").unwrap();
    tell = other;
    tell.append(&id, &[1500; 8000]).unwrap();
    let marked = run(&mut tell, &id, "meetingMark").unwrap();
    assert_eq!(marked["markers"][0]["t"], 1.);
    run(&mut tell, &id, "meetingStop").unwrap();
    run(&mut tell, &id, "meetingResume").unwrap();
    tell.append(&id, &[1900; 8000]).unwrap();
    assert_eq!(
        run(&mut tell, &id, "meetingStop").unwrap()["duration_sec"],
        1.5
    );
    assert_eq!(run(&mut tell, "../other", "meetingDetail"), Err("meeting"));
    assert!(
        serde_json::from_value::<Request>(json!({"op":"meetingStart","title":"Test"})).is_err()
    );
    assert!(
        serde_json::from_value::<Request>(json!({"op":"meetingStart","consent":"none"})).is_err()
    );
    assert!(serde_json::from_value::<Request>(
        json!({"op":"meetingStart","consent":"chat","privacy_profile":"unknown"})
    )
    .is_err());
    assert!(serde_json::from_value::<Request>(
        json!({"op":"meetingResume","id":id,"local_only":false})
    )
    .is_err());
}

#[test]
fn model_empty_and_timeout_leave_audio_and_partial_transcript_retryable() {
    struct FailSecond(AtomicUsize);
    impl AsrEngine for FailSecond {
        fn name(&self) -> String {
            "test".into()
        }
        fn transcribe(&self, _: &[f32], _: u32) -> std::result::Result<String, AsrError> {
            match self.0.fetch_add(1, Ordering::SeqCst) {
                0 => Ok("Eins".into()),
                1 => Err(AsrError::Incomplete {
                    text: "Zwischenstand".into(),
                    reason: "injected".into(),
                }),
                _ => Err(AsrError::Hung("timeout".into())),
            }
        }
    }
    let (dir, mut tell) = fixture();
    let id = start(&mut tell);
    tell.append(&id, &vec![2700; 31 * 16000]).unwrap();
    run(&mut tell, &id, "meetingStop").unwrap();
    let request = serde_json::from_value(json!({"op":"meetingTranscribe","id":id})).unwrap();
    assert_eq!(tell.request(request, |_| Err("model")), Err("model"));
    assert_eq!(transcribe(&mut tell, &id, &MockAsr::text("")), Err("empty"));
    let injected = FailSecond(0.into());
    assert_eq!(transcribe(&mut tell, &id, &injected), Err("asr"));
    let mut reopened = Tell::open(dir.path()).unwrap();
    let partial = run(&mut reopened, &id, "meetingDetail").unwrap();
    assert_eq!(partial["segments"][0]["text"], "Eins");
    assert_eq!(partial["partial_text"], "Zwischenstand");
    assert_eq!(partial["status"], "stopped");
    assert_eq!(transcribe(&mut reopened, &id, &injected), Err("asr"));
    assert_eq!(run(&mut reopened, &id, "meetingDetail").unwrap(), partial);
    let mock = MockAsr::text("Zwei");
    let complete = transcribe(&mut reopened, &id, &mock).unwrap();
    assert_eq!(mock.calls(), [16000]);
    assert!(complete["partial_text"].is_null());
    assert_eq!(complete["segment_count"], 2);
    assert_eq!(complete["segments"][1]["start"], 30.);
    assert_eq!(complete["segments"][1]["end"], 31.);
    assert_eq!(complete["segments"][1]["text"], "Zwei");
    assert_eq!(complete["status"], "complete");
    assert_eq!(run(&mut reopened, &id, "meetingResume"), Err("meeting"));
    run(&mut reopened, &id, "meetingDelete").unwrap();
    assert_eq!(run(&mut reopened, &id, "meetingDetail"), Err("meeting"));
    assert_eq!(
        command(&mut reopened, json!({"op":"meetingList"})).unwrap()["meetings"],
        json!([])
    );
}

#[test]
fn long_meeting_chunks_have_no_gaps_or_tiny_tail() {
    let (_dir, mut tell) = fixture();
    let id = start(&mut tell);
    let block = vec![1200; 30 * 16000];
    for _ in 0..40 {
        tell.append(&id, &block).unwrap();
    }
    tell.append(&id, &[900; 17]).unwrap();
    run(&mut tell, &id, "meetingStop").unwrap();
    let engine = MockAsr::text("Abschnitt.");
    let result = transcribe(&mut tell, &id, &engine).unwrap();
    let calls = engine.calls();
    assert_eq!(calls.iter().sum::<usize>(), 20 * 60 * 16000 + 17);
    assert!(calls.iter().all(|n| (1600..=30 * 16000).contains(n)));
    let segments = result["segments"].as_array().unwrap();
    assert_eq!(segments.len(), 41);
    assert!(segments
        .windows(2)
        .all(|pair| pair[0]["end"] == pair[1]["start"]));
    assert_eq!(segments.last().unwrap()["end"], result["duration_sec"]);
}

#[test]
fn quiet_boundary_preserves_exact_samples_and_restarts_at_the_committed_offset() {
    struct Inspect(std::sync::Mutex<Vec<i16>>);
    impl AsrEngine for Inspect {
        fn name(&self) -> String {
            "fixture".into()
        }
        fn transcribe(&self, samples: &[f32], _: u32) -> std::result::Result<String, AsrError> {
            self.0
                .lock()
                .unwrap()
                .extend(samples.iter().map(|n| (32768. * n) as i16));
            Ok("Abschnitt".into())
        }
    }
    let (_dir, mut tell) = fixture();
    let id = start(&mut tell);
    let mut pcm: Vec<_> = (0..35 * 16000).map(|i| (1000 + i % 2000) as i16).collect();
    pcm[27 * 16000..27 * 16000 + 1600].fill(0);
    tell.append(&id, &pcm).unwrap();
    run(&mut tell, &id, "meetingStop").unwrap();
    let engine = Inspect(std::sync::Mutex::default());
    let m = transcribe(&mut tell, &id, &engine).unwrap();
    assert_eq!(m["segments"][0]["end"], 27.05);
    assert_eq!(m["segments"][1]["start"], 27.05);
    assert!(*engine.0.lock().unwrap() == pcm);
}

#[test]
fn low_background_noise_does_not_hide_later_speech() {
    let (_dir, mut tell) = fixture();
    let id = start(&mut tell);
    tell.append(&id, &vec![12; 30 * 16000]).unwrap();
    tell.append(&id, &[2500; 16000]).unwrap();
    run(&mut tell, &id, "meetingStop").unwrap();
    let mock = MockAsr::scripted(vec![Ok("".into()), Ok("Ende.".into())]);
    let m = transcribe(&mut tell, &id, &mock).unwrap();
    assert_eq!(m["segments"][0]["start"], 30.);
    assert_eq!(m["segments"][0]["text"], "Ende.");
    assert_eq!(mock.calls(), [480000, 16000]);
}

#[test]
fn loud_noise_without_words_does_not_block_later_speech_and_stays_retryable() {
    let (_dir, mut tell) = fixture();
    let id = start(&mut tell);
    tell.append(&id, &vec![2700; 30 * 16000]).unwrap();
    tell.append(&id, &[2500; 16000]).unwrap();
    run(&mut tell, &id, "meetingStop").unwrap();
    // The long decoder asks once more about a loud section without text.
    let mock = MockAsr::scripted(vec![Ok("".into()), Ok("".into()), Ok("Ende.".into())]);
    let m = transcribe(&mut tell, &id, &mock).unwrap();
    assert_eq!(m["status"], "stopped");
    assert_eq!(m["segment_count"], 1);
    assert_eq!(m["segments"][0]["start"], 30.);
    assert_eq!(m["segments"][0]["text"], "Ende.");
    assert_eq!(m["partial_text"], "Abschnitt ohne Text: 00:00–00:30");
    assert_eq!(mock.calls(), [480000, 480000, 16000]);

    // Retrying re-decodes only the missed section and completes the meeting in order.
    let retry = MockAsr::scripted(vec![Ok("Anfang.".into())]);
    let complete = transcribe(&mut tell, &id, &retry).unwrap();
    assert_eq!(retry.calls(), [480000]);
    assert_eq!(complete["status"], "complete");
    assert!(complete["partial_text"].is_null());
    assert_eq!(complete["segment_count"], 2);
    assert_eq!(complete["segments"][0]["start"], 0.);
    assert_eq!(complete["segments"][0]["end"], 30.);
    assert_eq!(complete["segments"][0]["text"], "Anfang.");
    assert_eq!(complete["segments"][1]["start"], 30.);
    assert_eq!(complete["segments"][1]["end"], 31.);
    assert_eq!(complete["segments"][1]["text"], "Ende.");
}

#[test]
fn gap_retry_preserves_remaining_gaps_across_reopen_after_first_gap() {
    let (dir, mut tell) = fixture();
    let id = start(&mut tell);
    tell.append(&id, &vec![2700; 30 * 16000]).unwrap();
    tell.append(&id, &vec![2700; 30 * 16000]).unwrap();
    tell.append(&id, &[2500; 16000]).unwrap();
    run(&mut tell, &id, "meetingStop").unwrap();

    // First pass misses both 30s sections but still transcribes the final speech.
    let first = MockAsr::scripted(vec![
        Ok("".into()),
        Ok("".into()),
        Ok("".into()),
        Ok("".into()),
        Ok("Ende.".into()),
    ]);
    let partial = transcribe(&mut tell, &id, &first).unwrap();
    assert_eq!(partial["status"], "stopped");
    assert_eq!(partial["segment_count"], 1);
    assert_eq!(
        partial["partial_text"],
        "Abschnitte ohne Text: 00:00–00:30, 00:30–01:00"
    );

    // Retry resolves gap A and saves, then aborts before gap B finishes.
    let interrupted = MockAsr::scripted(vec![Ok("Eins.".into()), Err("aborted".into())]);
    assert_eq!(transcribe(&mut tell, &id, &interrupted), Err("asr"));

    // Reopening from disk must still know about gap B and never mark complete early.
    let mut reopened = Tell::open(dir.path()).unwrap();
    let after_reopen = run(&mut reopened, &id, "meetingDetail").unwrap();
    assert_eq!(after_reopen["status"], "stopped");
    assert_eq!(after_reopen["segment_count"], 2);
    assert_eq!(after_reopen["segments"][0]["text"], "Eins.");
    assert_eq!(after_reopen["segments"][1]["text"], "Ende.");
    assert_eq!(
        after_reopen["partial_text"],
        "Abschnitt ohne Text: 00:30–01:00"
    );

    // Final retry decodes only gap B and completes in chronological order.
    let finish = MockAsr::scripted(vec![Ok("Zwei.".into())]);
    let complete = transcribe(&mut reopened, &id, &finish).unwrap();
    assert_eq!(finish.calls(), [480000]);
    assert_eq!(complete["status"], "complete");
    assert!(complete["partial_text"].is_null());
    assert_eq!(complete["segment_count"], 3);
    assert_eq!(complete["segments"][0]["text"], "Eins.");
    assert_eq!(complete["segments"][1]["text"], "Zwei.");
    assert_eq!(complete["segments"][2]["text"], "Ende.");
}

#[test]
fn pause_right_after_thirty_seconds_still_splits_cleanly() {
    let (_dir, mut tell) = fixture();
    let id = record_with_pauses(&mut tell, &[30 * 16000 + 800, 5 * 16000]);
    let mock = MockAsr::scripted(vec![
        Ok("Teil eins.".into()),
        Ok("Ende eins.".into()),
        Ok("Teil zwei.".into()),
    ]);
    let m = transcribe(&mut tell, &id, &mock).unwrap();
    assert_eq!(mock.calls(), [30 * 16000 - 800, 1600, 5 * 16000]);
    assert_eq!(m["status"], "complete");
    assert_eq!(m["segment_count"], 3);
    assert_eq!(m["segments"][1]["end"], 30.05);
    assert_eq!(m["segments"][2]["start"], 30.05);
    assert_eq!(m["segments"][2]["text"], "Teil zwei.");
}

/// Records each length in samples, with a pause and a resume between two of them.
fn record_with_pauses(tell: &mut Tell, lengths: &[usize]) -> String {
    let id = start(tell);
    for (i, &length) in lengths.iter().enumerate() {
        if i > 0 {
            run(tell, &id, "meetingPause").unwrap();
            run(tell, &id, "meetingResume").unwrap();
        }
        tell.append(&id, &vec![2500; length]).unwrap();
    }
    run(tell, &id, "meetingStop").unwrap();
    id
}

#[test]
fn pause_splits_transcript_segments_across_boundary() {
    let (dir, mut tell) = fixture();
    let id = record_with_pauses(&mut tell, &[5 * 16000, 5 * 16000]);
    let mock = MockAsr::scripted(vec![Ok("Vorher.".into()), Ok("Nachher.".into())]);
    let m = transcribe(&mut tell, &id, &mock).unwrap();
    assert_eq!(mock.calls(), [80000, 80000]);
    assert_eq!(m["segment_count"], 2);
    assert_eq!(m["segments"][0]["end"], 5.);
    assert_eq!(m["segments"][1]["start"], 5.);
    assert_eq!(m["segments"][1]["end"], 10.);
    assert_eq!(m["segments"][1]["text"], "Nachher.");
    assert_eq!(m["markers"], json!([]));

    // A meeting saved by an earlier version does not know its pauses.
    let path = dir.path().join(format!("data/meetings/{id}.json"));
    let mut saved: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(
        saved.as_object_mut().unwrap().remove("cuts"),
        Some(json!([80000]))
    );
    fs::write(&path, serde_json::to_vec(&saved).unwrap()).unwrap();
    assert_eq!(run(&mut tell, &id, "meetingDetail").unwrap(), m);
}

#[test]
fn pause_boundary_never_leaves_a_part_too_short_to_decode() {
    let long = 5 * 16000;
    for (lengths, calls) in [
        (vec![800, long], vec![long + 800]),
        (vec![long, 800], vec![long + 800]),
        (vec![long, 800, long], vec![long, long + 800]),
        (vec![0, long], vec![long]),
        (vec![1600, 1600], vec![1600, 1600]),
        (vec![28 * 16000, long], vec![28 * 16000, long]),
    ] {
        let (_dir, mut tell) = fixture();
        let id = record_with_pauses(&mut tell, &lengths);
        let mock = MockAsr::text("Abschnitt.");
        let m = transcribe(&mut tell, &id, &mock).unwrap();
        assert_eq!(mock.calls(), calls, "{lengths:?}");
        assert_eq!(m["status"], "complete");
    }
}
