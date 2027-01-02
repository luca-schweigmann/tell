//! Audio-Sicherheit („Kein Diktat geht verloren“): Absturz mitten in der Aufnahme, Fehler bei Erkennung und Einfügen, Erfolg.
//! Erkennung und Einfügen sind gemockt (kein Modell, keine Tasten, keine Zwischenablage).

use std::fs;
use std::path::PathBuf;
use std::sync::Mutex;
use tell_core::asr::{AsrEngine, AsrError, LanguageSelection, MockAsr};
use tell_core::platform::{InjectError, TextInjector};
use tell_core::recorder::{DeliverError, RawText, RecordingStore, SafeRecorder, SessionState};
use tell_core::wav;

/// Fügt nichts ein, merkt sich nur Texte; prüft optional, dass der Text beim Einfügen schon auf der Platte liegt
struct FakeInjector {
    inserted: Mutex<Vec<String>>,
    fail: Mutex<bool>,
    must_exist: Mutex<Option<PathBuf>>,
    existed_at_insert: Mutex<Option<bool>>,
    must_not_exist: Mutex<Option<PathBuf>>,
    absent_at_insert: Mutex<Option<bool>>,
}

impl FakeInjector {
    fn new(fail: bool) -> Self {
        Self { inserted: Mutex::new(vec![]), fail: Mutex::new(fail), must_exist: Mutex::new(None), existed_at_insert: Mutex::new(None),
               must_not_exist: Mutex::new(None), absent_at_insert: Mutex::new(None) }
    }
    fn texts(&self) -> Vec<String> {
        self.inserted.lock().unwrap().clone()
    }
}

impl TextInjector for FakeInjector {
    fn name(&self) -> &'static str {
        "fake"
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        if let Some(p) = self.must_exist.lock().unwrap().as_ref() {
            *self.existed_at_insert.lock().unwrap() = Some(fs::read_to_string(p).map(|t| t == text).unwrap_or(false));
        }
        if let Some(p) = self.must_not_exist.lock().unwrap().as_ref() {
            *self.absent_at_insert.lock().unwrap() = Some(!p.exists());
        }
        if *self.fail.lock().unwrap() {
            return Err(InjectError::Command { program: "wtype".into(), status: 1, stderr: "kein Fokus".into() });
        }
        self.inserted.lock().unwrap().push(text.to_string());
        Ok(())
    }
}

fn pcm(seconds: f32, rate: u32) -> Vec<i16> {
    (0..(seconds * rate as f32) as usize).map(|i| ((i % 2000) as i16) - 1000).collect()
}

fn record(store: &RecordingStore, samples: &[i16]) -> tell_core::recorder::Recording {
    let mut rec = store.start(16_000).unwrap();
    for block in samples.chunks(1600) {
        rec.write_block(block).unwrap();
    }
    rec.finish().unwrap()
}

fn identity(t: &str) -> String {
    t.to_string()
}

#[test]
fn header_is_valid_after_every_block() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut rec = store.start(16_000).unwrap();
    let part = rec.part_path().to_path_buf();
    let all = pcm(1.0, 16_000);
    for (i, block) in all.chunks(1600).enumerate() {
        rec.write_block(block).unwrap();
        // mitten in der Aufnahme von außen lesen: gültiges WAV mit allen bisherigen Samples
        let got = wav::read_pcm16(&part).unwrap();
        assert_eq!(got.samples.len(), (i + 1) * 1600);
        assert_eq!(wav::read_info(&part).unwrap().unwrap().declared_data_bytes as usize, (i + 1) * 3200, "Kopf stimmt nach Block {i}");
    }
    assert_eq!(rec.samples(), 16_000);
    assert!((rec.seconds() - 1.0).abs() < 1e-9);
}

#[test]
fn crash_mid_recording_leaves_recoverable_audio_of_correct_length() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let all = pcm(3.0, 16_000);
    {
        let mut rec = store.start(16_000).unwrap();
        for block in all.chunks(1600) {
            rec.write_block(block).unwrap();
        }
        // Drop ohne finish
    }
    assert_eq!(fs::read_dir(dir.path()).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".wav.part")).count(), 1);
    let pending = store.recover().unwrap();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].state, SessionState::Recorded);
    assert!((pending[0].seconds - 3.0).abs() < 1e-6, "{}", pending[0].seconds);
    let back = wav::read_pcm16(&pending[0].wav).unwrap();
    assert_eq!((back.sample_rate, back.channels), (16_000, 1));
    assert_eq!(back.samples, all, "kein einziges Sample verloren");
    assert!(!pending[0].wav.to_string_lossy().ends_with(".part"));
    assert!(fs::read_dir(dir.path()).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().ends_with(".part")));
}

#[test]
fn hard_kill_without_drop_and_stale_header_is_repaired_from_file_size() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let all = pcm(2.0, 16_000);
    let mut rec = store.start(16_000).unwrap();
    for block in all.chunks(1600) {
        rec.write_block(block).unwrap();
    }
    let part = rec.part_path().to_path_buf();
    drop(rec);
    // der Absturz kam, bevor der Kopf nachgezogen wurde: Längen im Kopf stehen auf 0, am Ende liegt ein halbes Sample
    let mut bytes = fs::read(&part).unwrap();
    bytes[4..8].copy_from_slice(&0u32.to_le_bytes());
    bytes[40..44].copy_from_slice(&0u32.to_le_bytes());
    bytes.push(0x7f);
    fs::write(&part, &bytes).unwrap();
    let pending = store.recover().unwrap();
    assert_eq!(pending.len(), 1);
    let back = wav::read_pcm16(&pending[0].wav).unwrap();
    assert_eq!(back.samples, all);
    assert_eq!(wav::read_info(&pending[0].wav).unwrap().unwrap().declared_data_bytes as usize, all.len() * 2);
}

#[test]
fn recover_leaves_an_active_recording_alone() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut rec = store.start(16_000).unwrap();
    let all = pcm(2.0, 16_000);
    // noch ohne Ton, dann mitten im Sprechen
    for half in all.chunks(16_000) {
        assert!(store.recover().unwrap().is_empty());
        assert!(rec.part_path().exists());
        rec.write_block(half).unwrap();
    }
    assert!(store.recover().unwrap().is_empty());
    let done = rec.finish().unwrap();
    assert_eq!(wav::read_pcm16(&done.wav).unwrap().samples, all);
    assert_eq!(store.recover().unwrap().len(), 1);
}

#[test]
fn recover_never_breaks_recordings_that_start_and_end_meanwhile() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let all = pcm(0.5, 16_000);
    std::thread::scope(|s| {
        let speaking = s.spawn(|| (0..200).for_each(|_| assert!(record(&store, &all).wav.exists())));
        while !speaking.is_finished() {
            store.recover().unwrap();
        }
    });
    assert_eq!(store.pending().len(), 200);
}

#[test]
fn empty_part_is_dropped_and_finished_ones_are_untouched() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    drop(store.start(16_000).unwrap()); // nur Kopf, kein Audio
    let rec = record(&store, &pcm(1.0, 16_000));
    let pending = store.recover().unwrap();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].id, rec.id);
    assert!(fs::read_dir(dir.path()).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().ends_with(".part")));
}

#[test]
fn asr_failure_keeps_the_audio() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let samples = pcm(2.0, 16_000);
    let rec = record(&store, &samples);
    let inj = FakeInjector::new(false);
    let err = store.deliver(&rec, &MockAsr::failing("Modell lädt nicht"), &identity, &inj).unwrap_err();
    assert!(matches!(err, DeliverError::Asr { .. }), "{err}");
    assert!(!err.text_saved());
    assert!(err.to_string().contains("Audio bleibt"), "{err}");
    assert!(inj.texts().is_empty(), "nichts eingefügt");
    assert_eq!(wav::read_pcm16(&rec.wav).unwrap().samples, samples, "Audio unversehrt");
    let pending = store.pending();
    assert_eq!((pending.len(), pending[0].state, pending[0].text.clone()), (1, SessionState::Recorded, None));
    // späterer zweiter Versuch mit gesundem Modell liefert
    let ok = store.deliver(&rec, &MockAsr::text("hallo welt"), &identity, &inj).unwrap();
    assert_eq!(ok.text, "hallo welt");
}

#[test]
fn nothing_recognized_keeps_the_audio() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let rec = record(&store, &pcm(1.0, 16_000));
    let inj = FakeInjector::new(false);
    let err = store.deliver(&rec, &MockAsr::text("  "), &identity, &inj).unwrap_err();
    assert!(matches!(err, DeliverError::NothingRecognized { .. }));
    assert!(rec.wav.exists() && inj.texts().is_empty());
}

/// Antwortet immer gleich und trägt die gewählten Diktiersprachen
struct Spoken(&'static str, Result<&'static str, &'static str>);
impl AsrEngine for Spoken {
    fn name(&self) -> String {
        "spoken".into()
    }
    fn languages(&self) -> LanguageSelection {
        LanguageSelection::parse(self.0)
    }
    fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
        match self.1 {
            Ok(text) => Ok(text.into()),
            Err(part) => Err(AsrError::Incomplete { text: part.into(), reason: "abgebrochen".into() }),
        }
    }
}

#[test]
fn foreign_script_is_not_understood_inserts_nothing_and_keeps_audio_and_raw_text() {
    for (languages, recognized) in [("de", Ok("何でしょう")), ("de,en", Ok("Danke 何でしょう")), ("de", Err("Спасибо за"))] {
        let dir = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(dir.path());
        let rec = record(&store, &pcm(1.0, 16_000));
        let inj = FakeInjector::new(false);
        let err = store.deliver(&rec, &Spoken(languages, recognized), &identity, &inj).unwrap_err();
        assert!(matches!(&err, DeliverError::NotUnderstood { reason, .. } if reason.contains("fremde Schrift")), "{err}");
        assert!(!err.hung() && inj.texts().is_empty() && !rec.text_path().exists());
        assert_eq!(wav::read_pcm16(&rec.wav).unwrap().samples.len(), 16_000);
        assert_eq!(fs::read_to_string(rec.raw_text_path()).unwrap(), recognized.unwrap_or_else(|part| part));
        let open: Vec<_> = store.pending().into_iter().map(|p| (p.state, p.text)).collect();
        assert_eq!(open, [(SessionState::Recorded, None)], "lässt sich mit anderer Sprachwahl nachholen");
        let marked = |store: &RecordingStore| store.recover().unwrap().into_iter().map(|p| (p.not_understood, p.auto_recover())).collect::<Vec<_>>();
        assert_eq!(marked(&store), [(true, false)], "kein Neustart hört dieselbe Aufnahme von selbst noch einmal");
        // Ausdrücklich mit derselben Sprachwahl: wieder nicht verstanden, sonst ändert sich nichts
        let again = store.catch_up(&Spoken(languages, recognized), &identity, true, None);
        assert!(again.len() == 1 && again[0].text.is_none() && rec.wav.exists(), "{again:?}");
        assert_eq!(marked(&store), [(true, false)]);
        store.deliver(&rec, &Spoken("auto", Ok("何でしょう")), &identity, &inj).unwrap();
        assert_eq!(inj.texts(), ["何でしょう"], "ohne Einschränkung bleibt alles wie bisher");
    }
}

/// Inkognito (`RawText::Never`): der Rohtext kommt auf keinem Weg auf die Platte, auch nicht bis zum Aufräumen
#[test]
fn raw_text_never_reaches_the_disk_without_permission() {
    for (recognized, inject_fails) in [(Ok("Hallo 先生"), false), (Err("Спасибо за"), false), (Ok("Hallo"), false), (Ok("Hallo"), true)] {
        for only_text in [false, true] {
            let saved = |raw_text| {
                let dir = tempfile::tempdir().unwrap();
                let store = RecordingStore::new(dir.path());
                let rec = record(&store, &pcm(1.0, 16_000));
                let asr = Spoken("de,en", recognized);
                if only_text {
                    let _ = store.transcribe_only_as(&rec, &asr, &identity, raw_text);
                } else {
                    let _ = store.deliver_as(&rec, &asr, &identity, &FakeInjector::new(inject_fails), raw_text);
                }
                rec.raw_text_path().exists()
            };
            assert!(!saved(RawText::Never), "{recognized:?}, nur Text: {only_text}");
            assert!(saved(RawText::Keep), "{recognized:?}, nur Text: {only_text}");
        }
    }
}

#[test]
fn chosen_scripts_and_symbols_are_inserted() {
    for (languages, text) in [("de,ru", "Спасибо, bis morgen"), ("ja", "何でしょう"), ("de", "Größe 5 µm, π ≈ 3,14, ça va 👍"), ("el", "Καλημέρα")] {
        let dir = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(dir.path());
        let rec = record(&store, &pcm(1.0, 16_000));
        let inj = FakeInjector::new(false);
        store.deliver(&rec, &Spoken(languages, Ok(text)), &identity, &inj).unwrap();
        assert_eq!(inj.texts(), [text]);
    }
}

#[test]
fn paste_failure_keeps_text_and_audio_and_retry_does_not_transcribe_again() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let rec = record(&store, &pcm(1.5, 16_000));
    let asr = MockAsr::text("ähm das ist ein Test");
    let broken = FakeInjector::new(true);
    *broken.must_exist.lock().unwrap() = Some(rec.text_path());
    let post = |t: &str| t.replace("ähm ", "");
    let err = store.deliver(&rec, &asr, &post, &broken).unwrap_err();
    let DeliverError::Inject { text, txt, .. } = &err else { panic!("{err}") };
    assert!(err.text_saved());
    assert_eq!(text, "das ist ein Test");
    assert_eq!(fs::read_to_string(txt).unwrap(), "das ist ein Test", "Text liegt auf der Platte");
    assert_eq!(fs::read_to_string(rec.raw_text_path()).unwrap(), "ähm das ist ein Test", "Rohtext ebenfalls");
    assert_eq!(*broken.existed_at_insert.lock().unwrap(), Some(true), "Text wurde VOR dem Einfügen gespeichert");
    assert!(rec.wav.exists(), "Audio bleibt");
    let pending = store.pending();
    assert_eq!((pending[0].state, pending[0].text.as_deref()), (SessionState::Transcribed, Some("das ist ein Test")));
    assert_eq!(asr.calls().len(), 1);

    // zweiter Versuch (Fokus ist wieder da): derselbe Text wird eingefügt, ohne neu zu erkennen
    let fixed = FakeInjector::new(false);
    let ok = store.deliver(&rec, &asr, &post, &fixed).unwrap();
    assert_eq!(fixed.texts(), vec!["das ist ein Test"]);
    assert_eq!(asr.calls().len(), 1, "keine zweite Erkennung");
    assert_eq!(ok.id, rec.id);
}

#[test]
fn only_the_final_text_is_written_before_inserting_and_raw_text_follows() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let rec = record(&store, &pcm(1.0, 16_000));
    let inj = FakeInjector::new(false);
    *inj.must_exist.lock().unwrap() = Some(rec.text_path());
    *inj.must_not_exist.lock().unwrap() = Some(rec.raw_text_path());
    let post = |t: &str| t.replace("ähm ", "");
    let ok = store.deliver(&rec, &MockAsr::text("ähm hallo"), &post, &inj).unwrap();
    assert_eq!((ok.raw.as_str(), ok.text.as_str()), ("ähm hallo", "hallo"));
    assert_eq!(*inj.existed_at_insert.lock().unwrap(), Some(true), "finaler Text liegt VOR dem Einfügen auf der Platte");
    assert_eq!(*inj.absent_at_insert.lock().unwrap(), Some(true), "kein zweiter Schreibvorgang vor dem Einfügen");
    assert_eq!(fs::read_to_string(rec.raw_text_path()).unwrap(), "ähm hallo", "Rohtext folgt nach dem Einfügen");
}

#[test]
fn success_marks_delivered_and_keeps_text() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let rec = record(&store, &pcm(1.0, 16_000));
    let inj = FakeInjector::new(false);
    let ok = store.deliver(&rec, &MockAsr::text("Hallo"), &identity, &inj).unwrap();
    assert_eq!(inj.texts(), vec!["Hallo"]);
    assert!(ok.done_wav.to_string_lossy().ends_with(".done.wav") && ok.done_wav.exists());
    assert!(!rec.wav.exists(), "aus .wav wird .done.wav");
    assert_eq!(fs::read_to_string(rec.text_path()).unwrap(), "Hallo");
    assert!(store.pending().is_empty(), "Status delivered: nichts mehr offen");
    assert!(store.recover().unwrap().is_empty());
}

#[test]
fn text_that_cannot_be_saved_never_reaches_the_injector() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let rec = record(&store, &pcm(1.0, 16_000));
    // an der Stelle des Textes steht ein Ordner: Schreiben scheitert
    fs::create_dir(rec.text_path()).unwrap();
    let inj = FakeInjector::new(false);
    let err = store.deliver(&rec, &MockAsr::text("Hallo"), &identity, &inj).unwrap_err();
    assert!(matches!(err, DeliverError::Persist { .. }), "{err}");
    assert!(inj.texts().is_empty(), "erst speichern, dann einfügen");
    assert!(rec.wav.exists());
}

#[test]
fn long_recording_is_transcribed_in_pieces_without_dropping_audio() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let samples = pcm(75.0, 16_000);
    let rec = record(&store, &samples);
    let asr = MockAsr::scripted(vec![Ok("eins".into()), Ok("zwei".into()), Ok("drei".into())]).with_max_segment(30.0);
    let inj = FakeInjector::new(false);
    let ok = store.deliver(&rec, &asr, &identity, &inj).unwrap();
    assert_eq!(ok.text, "eins zwei drei");
    let calls = asr.calls();
    assert_eq!(calls.len(), 3);
    assert_eq!(calls.iter().sum::<usize>(), samples.len(), "jedes Sample wurde erkannt");
    assert!(calls.iter().all(|c| *c <= 30 * 16_000));
}

#[cfg(unix)]
#[test]
fn files_and_dir_are_private() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let rec_dir = dir.path().join("data/recordings");
    let store = RecordingStore::new(&rec_dir);
    let rec = record(&store, &pcm(0.5, 16_000));
    let mode = |p: &std::path::Path| fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&rec_dir), 0o700);
    assert_eq!(mode(&rec.wav), 0o600);
    store.deliver(&rec, &MockAsr::text("x"), &identity, &FakeInjector::new(false)).unwrap();
    assert_eq!(mode(&rec.text_path()), 0o600);
}

#[test]
fn discard_removes_the_part_file() {
    let dir = tempfile::tempdir().unwrap();
    let mut rec = SafeRecorder::start(dir.path(), 16_000).unwrap();
    rec.write_block(&pcm(0.2, 16_000)).unwrap();
    let part = rec.part_path().to_path_buf();
    rec.discard();
    assert!(!part.exists());
}

#[test]
fn retention_keeps_five_recent_done_recordings_and_never_touches_pending_ones() {
    use std::time::{Duration, SystemTime};
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let header = wav::header(16_000, 16_000, 1);
    let write = |name: &str| fs::write(dir.path().join(name), [&header[..], &vec![0u8; 32_000][..]].concat()).unwrap();
    // 8 zugestellte mit Text, 2 offene (eine davon uralt), eine halb geschriebene
    for i in 0..8 {
        write(&format!("rec-20261201-10000{i}-aaaa.done.wav"));
        fs::write(dir.path().join(format!("rec-20261201-10000{i}-aaaa.txt")), "Text bleibt").unwrap();
    }
    write("rec-20261101-090000-bbbb.wav");
    write("rec-20261203-090000-cccc.wav");
    write("rec-20261203-090001-dddd.wav.part");

    let removed = store.prune_done(SystemTime::now());
    let mut names: Vec<String> = removed.iter().map(|p| p.file_name().unwrap().to_string_lossy().to_string()).collect();
    names.sort();
    assert_eq!(names, vec!["rec-20261201-100000-aaaa.done.wav", "rec-20261201-100001-aaaa.done.wav", "rec-20261201-100002-aaaa.done.wav"]);
    for i in 3..8 {
        assert!(dir.path().join(format!("rec-20261201-10000{i}-aaaa.done.wav")).exists(), "die neuesten 5 bleiben");
    }
    for i in 0..8 {
        assert!(dir.path().join(format!("rec-20261201-10000{i}-aaaa.txt")).exists(), "Text bleibt als Verlauf");
    }
    // Eine Woche später: alle zugestellten sind zu alt, offene bleiben trotzdem
    let later = SystemTime::now() + Duration::from_secs(8 * 24 * 3600);
    assert_eq!(store.prune_done(later).len(), 5);
    for open in ["rec-20261101-090000-bbbb.wav", "rec-20261203-090000-cccc.wav", "rec-20261203-090001-dddd.wav.part"] {
        assert!(dir.path().join(open).exists(), "{open} ist nicht zugestellt und bleibt");
    }
    assert_eq!(store.pending().len(), 2);
}

#[test]
fn delivering_prunes_old_done_recordings() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let injector = FakeInjector::new(false);
    for _ in 0..(tell_core::recorder::KEEP_DONE + 3) {
        let rec = record(&store, &pcm(0.5, 16_000));
        store.deliver(&rec, &MockAsr::text("hallo"), &identity, &injector).unwrap();
    }
    let done = fs::read_dir(dir.path()).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".done.wav")).count();
    assert_eq!(done, tell_core::recorder::KEEP_DONE);
}

#[test]
fn transcribe_only_saves_text_without_inserting_and_keeps_it_pending() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let rec = record(&store, &pcm(1.0, 16_000));
    assert_eq!(store.transcribe_only(&rec, &MockAsr::text("nachgeholt"), &identity).unwrap(), "nachgeholt");
    let p = store.pending();
    assert_eq!((p.len(), p[0].state, p[0].text.as_deref()), (1, SessionState::Transcribed, Some("nachgeholt")));
    // zweiter Lauf erkennt nicht neu
    assert_eq!(store.transcribe_only(&rec, &MockAsr::failing("darf nicht laufen"), &identity).unwrap(), "nachgeholt");
    store.mark_done(&rec).unwrap();
    assert!(store.pending().is_empty());
}

#[test]
fn catching_up_saves_text_never_inserts_keeps_failures_open_and_can_mark_done() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut ids = Vec::new();
    for _ in 0..2 {
        let mut r = store.start(16_000).unwrap();
        r.write_block(&vec![900i16; 16_000]).unwrap();
        ids.push(r.finish().unwrap().id);
    }
    let post = |raw: &str| format!("{raw}.");
    // Rückstand beim Start: nur die genannte, Text gesichert, bleibt offen
    let only = vec![ids[0].clone()];
    let got = store.catch_up(&MockAsr::text("alt"), &post, false, Some(&only));
    assert_eq!(got.len(), 1);
    assert_eq!((got[0].id.as_str(), got[0].text.as_deref()), (ids[0].as_str(), Some("alt.")));
    assert_eq!(store.pending().len(), 2);
    // scheitert die Erkennung, bleibt alles offen
    let failed = store.catch_up(&MockAsr::failing("Modell fehlt"), &post, true, None);
    assert_eq!(failed.iter().filter(|c| c.error.is_some()).count(), 1, "nur die ohne gesicherten Text scheitert");
    assert_eq!(store.pending().len(), 1);
    // `tell recover --transcribe`: der Rest wird erkannt und erledigt
    let done = store.catch_up(&MockAsr::text("neu"), &post, true, None);
    assert_eq!(done[0].text.as_deref(), Some("neu."));
    assert!(store.pending().is_empty());
}

/// Hängt bei der Aufnahme mit genau dieser Länge (eine kaputte WAV), erkennt alle anderen sofort
struct PoisonedAt(usize);

impl tell_core::asr::AsrEngine for PoisonedAt {
    fn name(&self) -> String {
        "gift".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, tell_core::asr::AsrError> {
        if s.len() == self.0 {
            std::thread::sleep(std::time::Duration::from_secs(10));
        }
        Ok(format!("{} Samples", s.len()))
    }
}

#[test]
fn a_recording_that_hangs_recognition_is_quarantined_kept_and_never_retried_automatically() {
    use std::sync::Arc;
    use std::time::{Duration, Instant};
    use tell_core::asr::Watchdog;
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut lens = std::collections::HashMap::new();
    for len in [16_000usize, 24_000, 32_000] {
        let mut r = store.start(16_000).unwrap();
        r.write_block(&vec![900i16; len]).unwrap();
        lens.insert(r.finish().unwrap().id, len);
    }
    // die Aufnahme, die das Nachholen zuerst nimmt (IDs aus derselben Sekunde ordnen sich zufällig)
    let poisoned = store.pending().last().unwrap().id.clone();
    let poison = lens[&poisoned];
    let post = |raw: &str| raw.to_string();

    // erste Engine hängt an der ersten: Quarantäne, Nachholen endet, nichts gelöscht
    let hung = Watchdog::new(Arc::new(PoisonedAt(poison)), Duration::from_millis(100));
    let t = Instant::now();
    let got = store.catch_up(&hung, &post, true, None);
    // Grenze: 0,1 s plus doppelte Audiolänge der zufällig zuerst gewählten Aufnahme (1–2 s → 2,1–4,1 s);
    // die Engine selbst bräuchte 10 s. Großzügiger Rand für Scheduling unter paralleler Testlast.
    let limit = Duration::from_millis(100) + Duration::from_secs_f64(poison as f64 / 16_000.0 * 2.0);
    assert!(t.elapsed() < limit + Duration::from_millis(2500), "zeitbegrenzt: {:?} (Grenze {limit:?})", t.elapsed());
    assert!(t.elapsed() < Duration::from_secs(8), "nicht auf die hängende Engine gewartet: {:?}", t.elapsed());
    assert_eq!(got.len(), 1, "nach dem Hänger keine weitere Aufnahme mit derselben Engine: {got:?}");
    assert!(got[0].error.as_deref().unwrap().contains("hing"), "{got:?}");
    let pending = store.pending();
    assert_eq!(pending.len(), 3, "WAV bleibt auf der Platte");
    let p = pending.iter().find(|p| p.id == poisoned).unwrap();
    assert!(p.quarantined && p.wav.exists() && fs::metadata(&p.wav).unwrap().len() > 44);

    // automatischer Rückstand beim nächsten Start lässt sie aus, die frische Engine holt die anderen nach
    let automatic: Vec<String> = store.pending().into_iter().filter(|p| !p.quarantined).map(|p| p.id).collect();
    assert_eq!(automatic.len(), 2);
    let fresh = Watchdog::new(Arc::new(PoisonedAt(poison)), Duration::from_millis(100));
    let got = store.catch_up(&fresh, &post, true, Some(&automatic));
    assert!(got.iter().all(|c| c.text.is_some()), "{got:?}");
    assert_eq!(store.pending().len(), 1);

    // ausdrücklich nachgeholt (z. B. nach einem Modellwechsel): klappt, Markierung verschwindet mit der Aufnahme
    let got = store.catch_up(&MockAsr::text("endlich"), &post, true, None);
    assert_eq!(got[0].text.as_deref(), Some("endlich"));
    assert!(store.pending().is_empty());
    assert!(fs::read_dir(dir.path()).unwrap().flatten().all(|e| !e.file_name().to_string_lossy().ends_with(".quarantine")));
}

#[test]
fn a_full_disk_quarantines_by_renaming_and_reports_when_even_that_fails() {
    use std::sync::Arc;
    use std::time::Duration;
    use tell_core::asr::Watchdog;
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let hung = || Watchdog::new(Arc::new(PoisonedAt(16_000)), Duration::from_millis(100));
    let post = |raw: &str| raw.to_string();
    let one_second = || {
        let mut r = store.start(16_000).unwrap();
        r.write_block(&vec![900i16; 16_000]).unwrap();
        r.finish().unwrap()
    };
    // Markierung lässt sich nicht anlegen (wie ENOSPC; ohne root nachgestellt: dort liegt ein Ordner)
    let rec = one_second();
    fs::create_dir_all(dir.path().join(format!("{}.quarantine/x", rec.id))).unwrap();
    let err = store.transcribe_only(&rec, &hung(), &post).unwrap_err();
    assert!(err.hung() && matches!(err, DeliverError::Asr { .. }), "{err}");
    let hang = dir.path().join(format!("{}.hang.wav", rec.id));
    assert!(hang.is_file() && !rec.wav.exists(), "umbenannt statt markiert: keine neuen Blöcke nötig");
    assert!(err.to_string().contains(".hang.wav"), "die Meldung zeigt, wo das Audio jetzt liegt: {err}");
    let p = store.pending().into_iter().find(|p| p.id == rec.id).expect("bleibt unter seiner ID offen");
    assert!(p.quarantined && p.wav == hang && p.seconds == 1.0, "{p:?}");
    let automatic: Vec<_> = store.pending().into_iter().filter(|p| !p.quarantined).collect();
    assert!(automatic.is_empty(), "der automatische Rückstand lässt sie aus: {automatic:?}");

    // auch Umbenennen geht nicht: ehrlicher Speicherfehler statt stiller Wiederholung beim nächsten Start
    let rec2 = one_second();
    for blocked in [format!("{}.quarantine/x", rec2.id), format!("{}.hang.wav/x", rec2.id)] {
        fs::create_dir_all(dir.path().join(blocked)).unwrap();
    }
    let err = store.deliver(&rec2, &hung(), &post, &FakeInjector::new(false)).unwrap_err();
    assert!(matches!(err, DeliverError::Stuck { .. }) && err.hung(), "{err}");
    assert!(err.to_string().contains("Speicher voll") && rec2.wav.is_file(), "{err}");
    let got = store.catch_up(&hung(), &post, false, Some(&[rec2.id.clone()]));
    assert!(got[0].stuck && got[0].error.as_deref().unwrap().contains("zurückstellen"), "{got:?}");

    // ausdrücklich nachgeholt: die umbenannte kommt dran und wird normal zugestellt
    fs::remove_dir_all(dir.path().join(format!("{}.quarantine", rec.id))).unwrap();
    let got = store.catch_up(&MockAsr::text("endlich"), &post, true, Some(&[rec.id.clone()]));
    assert_eq!(got[0].text.as_deref(), Some("endlich"));
    assert!(dir.path().join(format!("{}.done.wav", rec.id)).is_file() && !hang.exists());
}

#[test]
fn quarantined_recordings_come_last_when_caught_up_by_hand() {
    use std::sync::Arc;
    use std::time::Duration;
    use tell_core::asr::Watchdog;
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut ids = Vec::new();
    for len in [16_000usize, 24_000] {
        let mut r = store.start(16_000).unwrap();
        r.write_block(&vec![900i16; len]).unwrap();
        ids.push(r.finish().unwrap().id);
    }
    store.catch_up(&Watchdog::new(Arc::new(PoisonedAt(16_000)), Duration::from_millis(100)), &|r: &str| r.to_string(), true, Some(&ids[..1]));
    assert!(store.pending().iter().any(|p| p.id == ids[0] && p.quarantined));
    // nochmal mit hängender Engine: zuerst die gesunde jüngere, dann die in Quarantäne
    let got = store.catch_up(&Watchdog::new(Arc::new(PoisonedAt(16_000)), Duration::from_millis(100)), &|r: &str| r.to_string(), true, None);
    assert_eq!(got.iter().map(|c| c.id.clone()).collect::<Vec<_>>(), vec![ids[1].clone(), ids[0].clone()]);
    assert!(got[0].text.is_some() && got[1].error.is_some());
}

#[test]
fn recover_discards_stubs_shorter_than_the_engine_minimum_instead_of_looping_on_them() {
    // 0, 10 und 1599 Samples sind kein Wort; onnxruntime brach darauf ab (SIGABRT) und systemd startete Tell endlos neu
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut abandoned = vec![];
    for samples in [0usize, 10, 1599, 1600] {
        let mut rec = store.start(16_000).unwrap();
        if samples > 0 {
            rec.write_block(&vec![500i16; samples]).unwrap();
        }
        abandoned.push(rec.part_path().to_path_buf());
        drop(rec);
    }
    let pending = store.recover().unwrap();
    assert_eq!(pending.len(), 1, "nur die mit 1600 Samples bleibt");
    assert_eq!(wav::read_pcm16(&pending[0].wav).unwrap().samples.len(), 1600);
    assert!(abandoned.iter().all(|p| !p.exists()), "keine .wav.part bleibt liegen");
    // zweiter Lauf: nichts Neues, nichts hängt
    assert_eq!(store.recover().unwrap().len(), 1);
}


#[test]
fn dictation_text_without_id_finds_the_latest_saved_text_including_failed_and_partial() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    // gescheitertes Diktat (nur Text, niemals zugestellt) und älteres zugestelltes
    fs::write(dir.path().join("rec-20261201-100000-aaaa.done.wav"), wav::header(0, 16_000, 1)).unwrap();
    fs::write(dir.path().join("rec-20261201-100000-aaaa.txt"), "alt").unwrap();
    fs::write(dir.path().join("rec-20261202-100000-bbbb.wav"), wav::header(0, 16_000, 1)).unwrap();
    fs::write(dir.path().join("rec-20261202-100000-bbbb.txt"), "gescheitert").unwrap();
    fs::write(dir.path().join("rec-20261202-100000-bbbb.raw.txt"), "roh").unwrap();
    let (id, _, text) = store.dictation_text(None).unwrap();
    assert_eq!((id.as_str(), text.as_str()), ("rec-20261202-100000-bbbb", "gescheitert"));
    // Teilaufnahme zählt genauso
    fs::write(dir.path().join("rec-20261203-100000-cccc-teil.wav"), wav::header(0, 16_000, 1)).unwrap();
    fs::write(dir.path().join("rec-20261203-100000-cccc-teil.txt"), "teilweise").unwrap();
    let (id, _, text) = store.dictation_text(None).unwrap();
    assert_eq!((id.as_str(), text.as_str()), ("rec-20261203-100000-cccc-teil", "teilweise"));
}

#[test]
fn pruning_is_batched_instead_of_scanning_on_every_delivery() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let injector = FakeInjector::new(false);
    for _ in 0..20 {
        let rec = record(&store, &pcm(0.2, 16_000));
        store.deliver(&rec, &MockAsr::text("x"), &identity, &injector).unwrap();
    }
    let done = fs::read_dir(dir.path()).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".done.wav")).count();
    // Bündelung (alle 8 Zustellungen) lässt nicht 20 Dateien auflaufen, scannt aber nicht bei jedem Erfolg.
    assert!(done <= tell_core::recorder::KEEP_DONE + 7, "gebündelt aufgeräumt: {done}");
    assert!(store.prune_done(std::time::SystemTime::now()).len() > 0, "manuelles Aufräumen entfernt den Rest");
    let done = fs::read_dir(dir.path()).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".done.wav")).count();
    assert_eq!(done, tell_core::recorder::KEEP_DONE);
}

#[test]
fn abort_discards_empty_partial_recordings() {
    let dir = tempfile::tempdir().unwrap();
    let store = tell_core::recorder::RecordingStore::new(dir.path());
    let mut rec = store.start(16_000).unwrap();
    rec.mark_partial();
    assert_eq!(rec.abort().unwrap(), None);
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);

    let mut rec = store.start(16_000).unwrap();
    rec.write_block(&[100; 1600]).unwrap();
    rec.mark_partial();
    assert_eq!(rec.abort().unwrap().unwrap().samples, 1600);
}

#[test]
fn aborted_spool_survives_failed_final_rename_without_automatic_transcription() {
    let dir = tempfile::tempdir().unwrap();
    let store = tell_core::recorder::RecordingStore::new(dir.path());
    let mut rec = store.start(16_000).unwrap();
    rec.write_block(&vec![111; 480_000]).unwrap();
    let collision = dir.path().join(format!("{}-aborted.wav", rec.id()));
    std::fs::create_dir(&collision).unwrap();
    assert!(rec.abort().is_err());
    let pending = store.recover().unwrap();
    assert_eq!(pending.len(), 1);
    assert!(!pending[0].auto_recover());
    assert_eq!(store.open(&pending[0]).unwrap().samples, 480_000);
}

/// Absturz bei 48 kHz: Die Rate steht im Kopf der `.wav.part` und bleibt. 16 kHz gilt nur, wenn dort nichts Brauchbares steht,
/// sonst liefe die gerettete Aufnahme dreimal zu langsam in die Erkennung.
#[test]
fn recover_keeps_the_sample_rate_of_the_part_header() {
    let damage: [(&str, &[(usize, &[u8])], u32); 4] = [
        ("heil", &[], 48_000),
        ("Kennung zerstört, Rate lesbar", &[(0, &[0; 4])], 48_000),
        ("Rate 0", &[(24, &[0; 4])], 16_000),
        ("Kopf nie geschrieben", &[(0, &[0; 44])], 16_000),
    ];
    for (what, patches, rate) in damage {
        let dir = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(dir.path());
        let mut rec = store.start(48_000).unwrap();
        rec.write_block(&vec![7; 48_000]).unwrap();
        let part = rec.part_path().to_path_buf();
        drop(rec);
        let mut bytes = fs::read(&part).unwrap();
        for (at, patch) in patches {
            bytes[*at..at + patch.len()].copy_from_slice(patch);
        }
        fs::write(&part, bytes).unwrap();
        let pending = store.recover().unwrap();
        let got = store.open(&pending[0]).unwrap();
        assert_eq!((got.sample_rate, got.samples), (rate, 48_000), "{what}");
        assert_eq!(wav::read_pcm16(&got.wav).unwrap().sample_rate, rate, "{what}");
    }
}

/// Schon das erste Umbenennen scheitert: Der Abbruch gilt trotzdem. Der Ton bleibt zum Nachholen von Hand, kommt aber nach dem
/// Neustart nie von selbst als Text an.
#[test]
fn abort_whose_rename_fails_is_never_transcribed_automatically() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path());
    let mut rec = store.start(16_000).unwrap();
    rec.write_block(&vec![111; 80_000]).unwrap();
    rec.mark_partial();
    fs::create_dir(dir.path().join(format!("{}-aborted.wav.part", rec.id()))).unwrap();
    let _ = rec.abort();
    let restarted = RecordingStore::new(dir.path());
    let pending = restarted.recover().unwrap();
    assert_eq!(pending.len(), 1, "der Ton bleibt erhalten");
    assert!(!pending[0].auto_recover(), "abgebrochen heißt abgebrochen: {:?}", pending[0]);
    assert_eq!(restarted.open(&pending[0]).unwrap().samples, 80_000);
}
