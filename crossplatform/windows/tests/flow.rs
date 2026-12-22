//! Der ganze Windows-Weg headless: Taste → Aufnahme auf Platte → Erkennung (Mock) → Nachbearbeitung → Einfügen über das
//! Fake-Betriebssystem. Geprüft wird die Regel „kein Diktat geht verloren“ für jedes Windows-Hindernis.

use std::fs;
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tell_core::asr::{transcribe_long, AsrEngine, AsrError, DecodeGate, MockAsr, SharedEngine};
use tell_core::recorder::{RecordingStore, SafeRecorder, SessionState};
use tell_win::insert::fake::FakeOs;
use tell_win::insert::{ClipboardContent, SafeInjector, Target};
use tell_win::session::{catch_up_notice, deliver, deliver_guarded, latest_text, MicCapture, Released, Session, SAMPLE_RATE};

/// Mikrofon, das beim Start sofort `pre_roll` Sekunden Vorpuffer und dann `seconds` Ton schreibt
struct TestMic {
    seconds: f64,
    pre_roll: f64,
    held: Option<SafeRecorder>,
    fail_start: bool,
    break_midway: bool,
}

impl TestMic {
    fn new(seconds: f64) -> Self {
        Self { seconds, pre_roll: 0.0, held: None, fail_start: false, break_midway: false }
    }
}

impl MicCapture for TestMic {
    fn start(&mut self, mut recorder: SafeRecorder, tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        if self.fail_start {
            return Err((Some(recorder), "Kein Mikrofon gefunden.".into()));
        }
        let pre_roll = (self.pre_roll * SAMPLE_RATE as f64) as usize;
        let total = pre_roll + (self.seconds * SAMPLE_RATE as f64) as usize;
        let block: Vec<i16> = (0..1600).map(|i| ((i as f32 * 0.2).sin() * 8000.0) as i16).collect();
        let mut written = 0;
        while written < total {
            let n = block.len().min(total - written);
            recorder.write_block(&block[..n]).unwrap();
            if let Some(tap) = &tap {
                tap.send(block[..n].to_vec()).unwrap();
            }
            written += n;
        }
        self.held = Some(recorder);
        Ok(pre_roll as u64) // `tap` fällt hier: die Aufnahme ist komplett geliefert
    }

    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        let warning = self.break_midway.then(|| "Das Mikrofon wurde getrennt.".to_string());
        self.held.take().map(|r| (r, warning))
    }
}

fn record(dir: &std::path::Path, mic: TestMic) -> (RecordingStore, Released) {
    let mut session = Session::new(RecordingStore::new(dir.join("data").join("recordings")), mic);
    session.press().unwrap();
    assert!(session.is_recording());
    let released = session.release();
    (RecordingStore::new(dir.join("data").join("recordings")), released)
}

fn ready(released: Released) -> tell_core::recorder::Recording {
    match released {
        Released::Ready(r) => r,
        other => panic!("erwartet: fertige Aufnahme, bekommen: {other:?}"),
    }
}

const SPOKEN: &str = "Die Größe beträgt fünf € für Müller, Maß und Söhne.";

#[test]
fn normal_dictation_is_typed_with_umlauts_and_marked_delivered() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(2.0));
    let rec = ready(released);
    assert!((rec.seconds() - 2.0).abs() < 0.01);

    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::Window(5));
    assert_eq!(report.notice, None);
    let text = report.text.unwrap();
    for c in ['ö', 'ä', 'ü', 'ß', '€'] {
        assert!(text.contains(c), "{c} fehlt in {text}");
    }
    assert_eq!(injector.os().0.lock().unwrap().typed.concat(), text);
    assert!(!report.on_clipboard);
    assert!(rec.done_path().exists() && !rec.wav.exists());
    assert_eq!(latest_text(store.dir()).as_deref(), Some(text.as_str()));
    assert!(store.pending().is_empty());
}

#[test]
fn focus_switch_into_a_password_field_keeps_the_recording_local_and_never_types_or_clips() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    assert!(rec.wav.exists(), "Aufnahme liegt zunächst auf der Platte");
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            // Beim Start war das Fenster zulässig; erst während der Erkennung wird der Fokus zum Passwortfeld.
            s.foreground = Some(5);
            s.password_fields = vec![5];
        }),
        true,
    );
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::Window(5));
    assert_eq!(report.text.as_deref(), Some("Die Größe beträgt fünf € für Müller, Maß und Söhne."));
    assert_eq!(report.notice.as_deref(), Some(tell_win::insert::LATE_PASSWORD_FIELD_NOTICE));
    assert!(!report.on_clipboard);
    assert!(rec.text_path().exists(), "Text bleibt lokal im Verlauf gesichert");
    assert!(rec.done_path().exists() || rec.wav.exists(), "Aufnahme wird nicht gelöscht");
    assert!(store.dictation_text(Some(&rec.id)).is_some());
    let os = injector.os().0.lock().unwrap();
    assert!(os.typed.is_empty() && os.pastes.is_empty());
    assert_eq!(os.sequence, 0, "Zwischenablage bleibt unberührt");
}

#[test]
fn admin_window_text_lands_in_history_and_clipboard_with_a_german_notice() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            s.foreground = Some(9);
            s.elevated = vec![9];
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
        }),
        true,
    );
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::Window(9));
    let text = report.text.unwrap();
    assert!(report.notice.unwrap().contains("Administratorrechten"));
    assert!(injector.os().0.lock().unwrap().typed.is_empty());
    assert_eq!(injector.os().clipboard(), ClipboardContent::Text(text.clone()));
    assert_eq!(fs::read_to_string(rec.text_path()).unwrap(), text);
    assert_eq!(latest_text(store.dir()), Some(text));
}

#[test]
fn focus_change_while_recognizing_does_not_type_into_the_other_window() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(2)), true);
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::Window(1));
    assert!(report.notice.unwrap().contains("gewechselt"));
    assert!(injector.os().0.lock().unwrap().typed.is_empty());
    assert_eq!(injector.os().clipboard(), ClipboardContent::Text(report.text.unwrap()));
}

#[test]
fn text_survives_when_neither_window_nor_clipboard_work_and_is_not_recognized_twice() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            s.foreground = None;
            s.fail_clipboard_write = true;
        }),
        true,
    );
    let asr = MockAsr::text(SPOKEN);
    let report = deliver(&store, home.path(), &rec, &asr, &injector, Target::Window(1));
    assert!(report.notice.unwrap().contains("im Verlauf gespeichert"));
    let pending = store.pending();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].state, SessionState::Transcribed);
    assert_eq!(pending[0].text, report.text);

    // „Offene Diktate nachholen“: nichts wird getippt, der gespeicherte Text wird nicht neu erkannt.
    injector.os().0.lock().unwrap().fail_clipboard_write = false;
    let again = deliver(&store, home.path(), &store.open(&pending[0]).unwrap(), &MockAsr::failing("darf nicht laufen"), &injector, Target::StoreOnly);
    assert_eq!(again.text, report.text);
    assert_eq!(again.notice, None);
    assert!(again.on_clipboard);
    assert!(store.pending().is_empty());
    assert!(injector.os().0.lock().unwrap().typed.is_empty());
}

#[test]
fn catching_up_with_a_dead_clipboard_stores_the_text_and_claims_nothing_else() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
            s.fail_clipboard_write = true;
        }),
        true,
    );
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::StoreOnly);
    let text = report.text.clone().unwrap();
    assert!(!report.on_clipboard);
    assert_eq!(injector.os().clipboard(), ClipboardContent::Text("alt".into()));
    assert!(store.pending().is_empty(), "der Text steht im Verlauf, das Diktat ist nicht mehr offen");
    assert_eq!(latest_text(store.dir()), Some(text));
    let notice = catch_up_notice(1, 0, report.on_clipboard);
    assert!(notice.contains("im Verlauf gespeichert") && !notice.contains("liegt in der Zwischenablage"), "{notice}");
}

#[test]
fn focus_lost_while_typing_stops_and_keeps_the_whole_text() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let spoken = format!("{SPOKEN} ").repeat(4);
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            s.foreground = Some(5);
            s.focus_after_batches = Some((1, 6));
        }),
        true,
    );
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(&spoken), &injector, Target::Window(5));
    let text = report.text.unwrap();
    assert!(report.notice.unwrap().contains("ein Teil steht schon dort"));
    assert!(report.on_clipboard);
    let os = injector.os().0.lock().unwrap();
    assert_eq!(os.typed.len(), 1, "nach dem Fokuswechsel wird nicht weitergetippt");
    assert_eq!(os.clipboard, Some(ClipboardContent::Text(text.clone())));
    assert_eq!(latest_text(store.dir()), Some(text));
}

#[test]
fn altgr_combination_held_half_a_second_leaves_no_recording_and_no_dictation() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("recordings");
    let mut session = Session::new(RecordingStore::new(&dir), TestMic::new(0.5));
    session.press().unwrap();
    session.cancel();
    assert!(!session.is_recording());
    assert_eq!(session.release(), Released::Idle, "das spätere Loslassen stellt nichts zu");
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 0);
    assert!(RecordingStore::new(&dir).pending().is_empty());
}

#[test]
fn failed_recognition_keeps_the_audio_for_a_later_retry() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(3.0));
    let rec = ready(released);
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let report = deliver(&store, home.path(), &rec, &MockAsr::failing("Modell fehlt"), &injector, Target::Window(5));
    assert_eq!(report.text, None);
    assert!(report.notice.unwrap().contains("Die Aufnahme ist gesichert"));
    let pending = store.pending();
    assert_eq!(pending[0].state, SessionState::Recorded);
    assert!((pending[0].seconds - 3.0).abs() < 0.01);

    let retry = deliver(&store, home.path(), &store.open(&pending[0]).unwrap(), &MockAsr::text(SPOKEN), &injector, Target::StoreOnly);
    assert!(retry.text.is_some());
    assert!(store.pending().is_empty());
}

#[test]
fn twenty_minutes_are_written_to_disk_and_delivered_through_the_clipboard() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(20.0 * 60.0));
    let rec = ready(released);
    assert!((rec.seconds() - 1200.0).abs() < 0.01);
    assert_eq!(fs::metadata(&rec.wav).unwrap().len(), 44 + 1200 * 16_000 * 2);

    let long = format!("{SPOKEN} ").repeat(60);
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            s.foreground = Some(5);
            s.clipboard = Some(ClipboardContent::Text("vorher".into()));
        }),
        true,
    );
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(&long), &injector, Target::Window(5));
    assert_eq!(report.notice, None);
    let os = injector.os().0.lock().unwrap();
    assert_eq!(os.pastes.len(), 1);
    assert_eq!(os.pastes[0], report.text.unwrap());
    assert_eq!(os.clipboard, Some(ClipboardContent::Text("vorher".into())));
}

#[test]
fn taps_are_discarded_and_a_missing_microphone_leaves_no_file_behind() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(0.1));
    assert_eq!(released, Released::TooShort);
    assert_eq!(fs::read_dir(store.dir()).unwrap().count(), 0);

    let mut mic = TestMic::new(1.0);
    mic.fail_start = true;
    let mut session = Session::new(RecordingStore::new(store.dir()), mic);
    assert_eq!(session.press().unwrap_err(), "Kein Mikrofon gefunden.");
    assert!(!session.is_recording());
    assert_eq!(session.release(), Released::Idle);
    assert_eq!(fs::read_dir(store.dir()).unwrap().count(), 0);
}

#[test]
fn microphone_unplugged_midway_still_delivers_what_was_recorded() {
    let home = tempfile::tempdir().unwrap();
    let mut mic = TestMic::new(0.2);
    mic.break_midway = true;
    let (_, released) = record(home.path(), mic);
    match released {
        Released::ReadyWithWarning(rec, w) => {
            assert!(rec.wav.exists());
            assert!(w.contains("getrennt"));
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn crash_during_recording_is_recovered_on_next_start() {
    let home = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(home.path().join("recordings"));
    let mut recorder = store.start(SAMPLE_RATE).unwrap();
    recorder.write_block(&vec![100i16; 32_000]).unwrap();
    drop(recorder); // endet ohne finish(): Datei wird geschlossen und bleibt als .wav.part liegen
    let pending = store.recover().unwrap();
    assert_eq!(pending.len(), 1);
    assert!((pending[0].seconds - 2.0).abs() < 0.01);
}

/// Erkennt jedes Stück als `wN` (N = Sekunden), zählt erkannte Samples, Stücke höchstens 10 s
struct Count(Mutex<usize>);

impl AsrEngine for Count {
    fn name(&self) -> String {
        "count".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        *self.0.lock().unwrap() += s.len();
        Ok(format!("w{}", s.len() / SAMPLE_RATE as usize))
    }
    fn max_segment_seconds(&self) -> Option<f32> {
        Some(10.0)
    }
}

/// Hängt wie eine festgefahrene native Bibliothek
struct Hang;

impl AsrEngine for Hang {
    fn name(&self) -> String {
        "hängt".into()
    }
    fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
        std::thread::sleep(Duration::from_secs(60));
        Ok("zu spät".into())
    }
}

#[test]
fn early_decoding_during_a_long_dictation_leaves_only_the_tail_after_release() {
    let home = tempfile::tempdir().unwrap();
    let early_engine: SharedEngine = Arc::new(Count(Mutex::new(0)));
    let source: tell_win::session::EngineSource = Arc::new(move || Some(early_engine.clone()));
    let mut session = Session::new(RecordingStore::new(home.path().join("rec")), TestMic::new(35.0)).with_early(source, Arc::default());
    session.press().unwrap();
    let rec = ready(session.release());
    let early = session.take_early();
    assert!(early.is_some(), "die Vorab-Erkennung gehört zur Aufnahme");

    let pcm = tell_core::wav::read_pcm16(&rec.wav).unwrap();
    let whole = transcribe_long(&Count(Mutex::new(0)), &tell_core::wav::to_f32(&pcm.samples), SAMPLE_RATE).unwrap();
    let tail = Arc::new(Count(Mutex::new(0)));
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let store = RecordingStore::new(home.path().join("rec"));
    let (report, hung) = deliver_guarded(&store, home.path(), &rec, tail.clone(), early, Duration::from_secs(30), &DecodeGate::default(), &injector, Target::Window(5));
    assert!(!hung);
    assert_eq!(report.text.as_deref(), Some(whole.as_str()), "gleicher Text wie ohne Vorab-Erkennung");
    let after = *tail.0.lock().unwrap();
    assert!(after <= 15 * SAMPLE_RATE as usize, "nach dem Loslassen nur der Rest: {after} Samples");
    assert!(store.pending().is_empty());
}

#[test]
fn a_hung_recognizer_gives_up_in_time_keeps_the_audio_and_never_blocks_the_next_dictation() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(0.5));
    let rec = ready(released);
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let t = Instant::now();
    let (report, hung) = deliver_guarded(&store, home.path(), &rec, Arc::new(Hang), None, Duration::from_millis(300), &DecodeGate::default(), &injector, Target::Window(5));
    assert!(t.elapsed() < Duration::from_secs(5), "Zeitgrenze 0,3 s + 2 × 0,5 s, gebraucht: {:?}", t.elapsed());
    assert!(hung, "die Engine gehört neu geladen");
    assert_eq!(report.text, None);
    let notice = report.notice.unwrap();
    assert!(notice.contains("hing") && notice.contains("gesichert"), "{notice}");
    assert!(injector.os().0.lock().unwrap().typed.is_empty(), "nichts eingefügt");
    let pending = store.pending();
    assert_eq!((pending.len(), pending[0].state), (1, SessionState::Recorded), "die WAV bleibt offen und lässt sich nachholen");
    assert!(pending[0].quarantined, "kein automatischer neuer Versuch mit derselben Aufnahme");

    // das nächste Diktat mit neu geladener Engine kommt normal an, das hängende nachgeholt auch
    let (_, released) = record(home.path(), TestMic::new(1.0));
    let next = ready(released);
    let (report, hung) = deliver_guarded(&store, home.path(), &next, Arc::new(MockAsr::text(SPOKEN)), None, Duration::from_secs(5), &DecodeGate::default(), &injector, Target::Window(5));
    assert!(!hung && report.notice.is_none() && report.text.is_some());
    let retry = deliver(&store, home.path(), &store.open(&store.pending()[0]).unwrap(), &MockAsr::text(SPOKEN), &injector, Target::StoreOnly);
    assert!(retry.text.is_some());
    assert!(store.pending().is_empty());
}

#[test]
fn pre_roll_is_recorded_but_does_not_turn_a_tap_into_a_dictation() {
    let home = tempfile::tempdir().unwrap();
    let mut tap = TestMic::new(0.1);
    tap.pre_roll = 0.3;
    let (store, released) = record(home.path(), tap);
    assert_eq!(released, Released::TooShort, "0,3 s Vorpuffer + 0,1 s Antippen bleibt ein Antippen");
    assert_eq!(fs::read_dir(store.dir()).unwrap().count(), 0);

    let mut real = TestMic::new(1.0);
    real.pre_roll = 0.3;
    let rec = ready(record(home.path(), real).1);
    assert!((rec.seconds() - 1.3).abs() < 0.01, "der Vorpuffer gehört zur Aufnahme: {}", rec.seconds());
}

/// Hängt nur bei Stücken der Vorab-Erkennung (die ersten 10 s), alles andere sofort
struct HangsEarly;
impl AsrEngine for HangsEarly {
    fn name(&self) -> String {
        "hängt früh".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        std::thread::sleep(Duration::from_secs(30));
        Ok(format!("{}", s.len()))
    }
    fn max_segment_seconds(&self) -> Option<f32> {
        Some(1.0)
    }
}

#[test]
fn a_hang_during_early_decoding_ends_the_delivery_at_once_and_asks_for_a_fresh_engine() {
    let home = tempfile::tempdir().unwrap();
    let source: tell_win::session::EngineSource = Arc::new(|| Some(Arc::new(HangsEarly) as SharedEngine));
    let mut session = Session::new(RecordingStore::new(home.path().join("rec")), TestMic::new(3.0)).with_early(source, Arc::default()).with_patience(Duration::from_millis(100));
    session.press().unwrap();
    let rec = ready(session.release());
    let early = session.take_early();
    let tail = Arc::new(Count(Mutex::new(0)));
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let store = RecordingStore::new(home.path().join("rec"));
    let t = Instant::now();
    let (report, hung) = deliver_guarded(&store, home.path(), &rec, tail.clone(), early, Duration::from_secs(5), &DecodeGate::default(), &injector, Target::Window(5));
    assert!(hung && report.text.is_none(), "{report:?}");
    // die Vorab-Erkennung gibt nach 0,1 s + 2 × 1 s auf; danach keine zweite Wartezeit (die wären 5 s + 2 × 3 s)
    assert!(t.elapsed() < Duration::from_secs(5), "{:?}", t.elapsed());
    assert_eq!(*tail.0.lock().unwrap(), 0, "die hängende Engine wird nicht noch einmal gefragt");
    assert!(report.notice.unwrap().contains("gesichert"));
    assert!(store.pending()[0].quarantined);
}

#[test]
fn delivery_waits_for_a_running_early_piece_instead_of_decoding_beside_it() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let gate = Arc::new(DecodeGate::default());
    let held = gate.clone();
    let (tx, rx) = std::sync::mpsc::channel();
    let early = std::thread::spawn(move || {
        let _turn = held.hold();
        tx.send(()).unwrap();
        std::thread::sleep(Duration::from_millis(300));
    });
    rx.recv().unwrap();
    let t = Instant::now();
    let (report, hung) = deliver_guarded(&store, home.path(), &rec, Arc::new(MockAsr::text(SPOKEN)), None, Duration::from_secs(5), &gate, &injector, Target::Window(5));
    assert!(t.elapsed() >= Duration::from_millis(200), "erst nach dem laufenden Stück: {:?}", t.elapsed());
    assert!(!hung && report.text.is_some());
    early.join().unwrap();
}

/// Mikrofon, das eine pausenreiche Eingabe liefert: Sprache → Stille → Sprache
struct PauseMic {
    pcm: Vec<i16>,
    held: Option<SafeRecorder>,
}

impl MicCapture for PauseMic {
    fn start(&mut self, mut recorder: SafeRecorder, tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        for block in self.pcm.chunks(1600) {
            recorder.write_block(block).unwrap();
            if let Some(tap) = &tap {
                tap.send(block.to_vec()).unwrap();
            }
        }
        self.held = Some(recorder);
        Ok(0)
    }
    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        self.held.take().map(|r| (r, None))
    }
}

#[test]
fn pause_rich_dictation_commits_phrase_before_release_and_decodes_only_tail() {
    let home = tempfile::tempdir().unwrap();
    let rate = SAMPLE_RATE as usize;
    let speech = |secs: usize| -> Vec<i16> { (0..secs * rate).map(|i| ((i as f32 * 0.2).sin() * 6000.0) as i16).collect() };
    let mut pcm = Vec::new();
    pcm.extend(speech(5));
    pcm.extend(vec![0i16; 15 * (rate / 10)]); // 1,5 s Denkpause
    pcm.extend(speech(3));

    let early_count = Arc::new(Count(Mutex::new(0)));
    let source: tell_win::session::EngineSource = {
        let e = early_count.clone();
        Arc::new(move || Some(e.clone() as SharedEngine))
    };
    let store = RecordingStore::new(home.path().join("data").join("recordings"));
    let gate = Arc::new(DecodeGate::default());
    let mut session = Session::new(RecordingStore::new(store.dir()), PauseMic { pcm: pcm.clone(), held: None }).with_early(source, gate.clone());
    session.press().unwrap();
    let rec = ready(session.release());
    let early = session.take_early();

    let tail_count = Arc::new(Count(Mutex::new(0)));
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let (report, hung) = deliver_guarded(&store, home.path(), &rec, tail_count.clone(), early, Duration::from_secs(5), &gate, &injector, Target::Window(5));
    assert!(!hung);
    let text = report.text.unwrap();
    assert!(text.contains("w5") && text.contains("w4"), "erster und zweiter Satz zusammengesetzt: {text}");
    let decoded_early = *early_count.0.lock().unwrap();
    let decoded_tail = *tail_count.0.lock().unwrap();
    // Die Pause committet bei 5,4 s (5 s Sprache + 400 ms Rand); Spekulationen davor zählen nur im early_engine
    let committed = 54 * (rate / 10);
    assert_eq!(decoded_tail, pcm.len() - committed, "nach dem Loslassen nur der Rest hinter der Pause");
    assert!(decoded_early >= committed, "die Pause wurde vorab erkannt ({decoded_early} / {committed})");
    assert!(decoded_tail < pcm.len() / 2, "über die Hälfte wurde schon während der Pause erkannt (Rest: {decoded_tail} / {})", pcm.len());
}

struct PrerollOnlyMic {
    pre_roll_secs: f64,
    fresh_secs: f64,
    held: Option<SafeRecorder>,
}

impl MicCapture for PrerollOnlyMic {
    fn start(&mut self, mut recorder: SafeRecorder, _tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
        let pre = (self.pre_roll_secs * SAMPLE_RATE as f64) as usize;
        let fresh = (self.fresh_secs * SAMPLE_RATE as f64) as usize;
        let total = pre + fresh;
        let block: Vec<i16> = (0..1600).map(|i| ((i as f32 * 0.2).sin() * 6000.0) as i16).collect();
        let mut written = 0;
        while written < total {
            let n = block.len().min(total - written);
            recorder.write_block(&block[..n]).unwrap();
            written += n;
        }
        self.held = Some(recorder);
        Ok(pre as u64)
    }
    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        self.held.take().map(|r| (r, None))
    }
}

#[test]
fn held_press_without_fresh_samples_reports_no_audio_and_never_submits_only_pre_roll() {
    use tell_win::session::{RecordingBinding, NO_AUDIO_NOTICE};
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("recordings");
    let store = RecordingStore::new(&dir);
    let mut session = Session::new(
        RecordingStore::new(&dir),
        PrerollOnlyMic { pre_roll_secs: 0.5, fresh_secs: 0.0, held: None },
    );
    let binding = RecordingBinding::new(tell_core::platform::TriggerId::Primary, 1);
    session.press_bound(binding).unwrap();
    let released = session.release_bound_at(binding, Some(Duration::from_secs(2)));
    assert_eq!(released, Released::NoAudio);
    assert_eq!(NO_AUDIO_NOTICE, "Kein Ton aufgenommen – bitte erneut diktieren");
    assert!(fs::read_dir(&dir).unwrap().count() == 0, "Vorpuffer allein wird verworfen und nicht zugestellt");
    assert!(store.pending().is_empty());

    // Kurzer physischer Tipp bleibt der stille Kurztipp.
    let mut session = Session::new(
        RecordingStore::new(&dir),
        PrerollOnlyMic { pre_roll_secs: 0.5, fresh_secs: 0.0, held: None },
    );
    session.press_bound(binding).unwrap();
    assert_eq!(session.release_bound_at(binding, Some(Duration::from_millis(100))), Released::TooShort);
}

#[test]
fn physical_long_hold_with_fresh_samples_is_delivered_even_when_short() {
    use tell_win::session::RecordingBinding;
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("recordings");
    let mut session = Session::new(
        RecordingStore::new(&dir),
        PrerollOnlyMic { pre_roll_secs: 0.2, fresh_secs: 0.1, held: None },
    );
    let binding = RecordingBinding::new(tell_core::platform::TriggerId::Primary, 1);
    session.press_bound(binding).unwrap();
    let rec = match session.release_bound_at(binding, Some(Duration::from_secs(1))) {
        Released::Ready(rec) => rec,
        other => panic!("{other:?}"),
    };
    assert!((rec.seconds() - 0.3).abs() < 0.01);
}

#[test]
fn incomplete_recognition_keeps_audio_and_partial_text_locally() {
    struct IncompleteAsr;
    impl AsrEngine for IncompleteAsr {
        fn name(&self) -> String {
            "incomplete".into()
        }
        fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
            Err(AsrError::Incomplete { text: "bisheriger Teiltext".into(), reason: "Token-Grenze".into() })
        }
    }
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let report = deliver(&store, home.path(), &rec, &IncompleteAsr, &injector, Target::Window(5));
    assert_eq!(report.text.as_deref(), Some("bisheriger Teiltext"));
    assert!(report.notice.unwrap().contains("unvollständig"));
    assert!(rec.wav.exists(), "Audio bleibt gesichert");
    assert!(rec.text_path().exists(), "Teiltext bleibt gesichert");
    assert_eq!(fs::read_to_string(rec.text_path()).unwrap(), "bisheriger Teiltext");
    let os = injector.os().0.lock().unwrap();
    assert!(os.typed.is_empty() && os.pastes.is_empty());
}

#[test]
fn mark_done_failure_after_successful_insertion_is_reported_separately() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    // Zielpfad blockieren, damit `mark_done()` (Umbenennen) scheitert, nachdem das Einfügen schon geklappt hat.
    fs::create_dir(rec.done_path()).unwrap();
    let injector = SafeInjector::new(FakeOs::with(|s| s.foreground = Some(5)), true);
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::Window(5));
    assert!(report.text.is_some());
    let notice = report.notice.unwrap();
    assert!(notice.contains("Eingefügt") && notice.contains("nicht als zugestellt markieren"), "{notice}");
    assert!(!notice.contains("Diktat ist fehlgeschlagen"));
    assert_eq!(injector.os().0.lock().unwrap().typed.concat(), report.text.unwrap());
}

#[test]
fn user_copy_during_recognition_keeps_its_clipboard_and_text_stays_in_history() {
    let home = tempfile::tempdir().unwrap();
    let (store, released) = record(home.path(), TestMic::new(1.0));
    let rec = ready(released);
    let injector = SafeInjector::new(
        FakeOs::with(|s| {
            s.foreground = Some(5);
            s.clipboard = Some(ClipboardContent::Text("alt".into()));
        }),
        true,
    );
    injector.remember_clipboard_sequence(0);
    {
        let mut os = injector.os().0.lock().unwrap();
        os.foreground = Some(6); // Fokuswechsel erzwingt den Clipboard-Fallback
        os.clipboard = Some(ClipboardContent::Text("vom Nutzer kopiert".into()));
        os.sequence = 1;
    }
    let report = deliver(&store, home.path(), &rec, &MockAsr::text(SPOKEN), &injector, Target::Window(5));
    assert_eq!(injector.os().clipboard(), ClipboardContent::Text("vom Nutzer kopiert".into()));
    assert_eq!(injector.os().0.lock().unwrap().sequence, 1, "kein keep_on_clipboard-Überschreiben");
    assert_eq!(report.notice.as_deref(), Some(tell_win::insert::NOTICE_HISTORY_ONLY));
    assert!(report.notice.unwrap().contains("Kopieren"));
    assert!(rec.text_path().exists());
}

#[test]
fn finish_text_honors_style_and_invalidates_stat_cache_on_config_or_glossary_change() {
    let home = tempfile::tempdir().unwrap();
    let paths = tell_core::home::Paths::new(home.path());
    tell_core::glossary::GlossaryStore::at_home(home.path()).set_alias("moritz", "Mauritz");
    let raw = "Ähm, hallo moritz, bitte. Bitte. Bitte. Bitte";

    // Standard: auto
    let auto = tell_win::session::finish_text(home.path(), raw);
    assert!(!auto.contains("Ähm") && auto.contains("Mauritz"), "auto: {auto}");

    // Umstellen auf light: Füllwort bleibt, Alias greift
    let mut cfg = tell_core::config::Config::load(&paths.config());
    cfg.set("style", "light").unwrap();
    let light = tell_win::session::finish_text(home.path(), raw);
    assert!(light.contains("Ähm") && light.contains("Mauritz"), "light: {light}");

    // Umstellen auf raw: unveränderter Rohtext
    cfg.set("style", "raw").unwrap();
    let verbatim = tell_win::session::finish_text(home.path(), raw);
    assert_eq!(verbatim, raw);

    // Zurück auf auto + neues Glossarwort: Cache erkennt Änderung sofort
    cfg.set("style", "auto").unwrap();
    tell_core::glossary::GlossaryStore::at_home(home.path()).set_alias("tellwin", "TellWin");
    let updated = tell_win::session::finish_text(home.path(), "Ähm, teste tellwin.");
    assert_eq!(updated, "Teste TellWin.");
}
