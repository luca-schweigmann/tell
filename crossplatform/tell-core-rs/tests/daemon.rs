//! Diktat-Dienst über den echten Unix-Socket; Mikrofon, Modell und Einfügen sind ersetzt.
#![cfg(unix)]

use serde_json::Value;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use tell_core::asr::{transcribe_long, AsrEngine, AsrError, MockAsr};
use tell_core::daemon::{request, request_json, Daemon, DaemonError, End, Engine, Services, Started, StopCapture, Stopper};
use tell_core::platform::{HotkeyEvent, InjectError, TextInjector, TriggerId};
use tell_core::recorder::{RecordingStore, SessionState};

#[derive(Clone, Default)]
struct Screen {
    pasted: Arc<Mutex<Vec<String>>>,
    hints: Arc<Mutex<Vec<String>>>,
    refuse: bool,
}

impl TextInjector for Screen {
    fn name(&self) -> &'static str {
        "test"
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        if self.refuse {
            return Err(InjectError::Unsupported("liegt in der Zwischenablage".into()));
        }
        self.pasted.lock().unwrap().push(text.into());
        Ok(())
    }
}

struct Run {
    dir: tempfile::TempDir,
    socket: PathBuf,
    screen: Screen,
    stopper: Stopper,
    thread: JoinHandle<Result<End, DaemonError>>,
    keys: std::sync::mpsc::Sender<HotkeyEvent>,
}

/// Mikrofon liefert beim Start sofort `pcm`
fn run(pcm: Vec<i16>, screen: Screen, patience: Duration, load: impl FnOnce() -> Result<Engine, AsrError> + Send + 'static) -> Run {
    run_with_pre_roll(pcm, 0, screen, patience, load)
}

/// Wie `run`; die ersten `pre_roll` Samples von `pcm` gelten als Vorpuffer vor dem Tastendruck
fn run_with_pre_roll(pcm: Vec<i16>, pre_roll: u64, screen: Screen, patience: Duration, load: impl FnOnce() -> Result<Engine, AsrError> + Send + 'static) -> Run {
    run_in(tempfile::tempdir().unwrap(), pcm, pre_roll, screen, patience, load)
}

/// Wie `run_with_pre_roll`, in einem schon vorbereiteten Ordner (Aufnahmen unter `recordings/`)
fn run_in(dir: tempfile::TempDir, pcm: Vec<i16>, pre_roll: u64, screen: Screen, patience: Duration, load: impl FnOnce() -> Result<Engine, AsrError> + Send + 'static) -> Run {
    let socket = dir.path().join("run/tell.sock");
    let hints = screen.hints.clone();
    let d = Daemon::bind(&socket, Services {
        recordings: dir.path().join("recordings"),
        load_engine: Box::new(load),
        capture: Box::new(move |mut on_block| {
            let pcm = pcm.clone();
            let t = std::thread::spawn(move || pcm.chunks(1600).for_each(&mut *on_block));
            let stop: StopCapture = Box::new(move || t.join().map_err(|_| "weg".into()));
            Ok(Started { stop, pre_roll })
        }),
        post: Box::new(|raw| raw.to_string()),
        injector: Box::new(screen.clone()),
        notify: Box::new(move |m| hints.lock().unwrap().push(m.into())),
        patience,
    })
    .unwrap();
    let (keys, events) = std::sync::mpsc::channel();
    d.follow(events);
    let stopper = d.stopper();
    Run { dir, socket, screen, stopper, thread: std::thread::spawn(move || d.run()), keys }
}

impl Run {
    fn ask(&self, cmd: &str) -> Value {
        request(&self.socket, cmd).unwrap()
    }
    fn pending(&self) -> Vec<(SessionState, Option<String>)> {
        RecordingStore::new(self.dir.path().join("recordings")).pending().into_iter().map(|p| (p.state, p.text)).collect()
    }
    fn end(self) -> Result<End, DaemonError> {
        self.stopper.stop();
        let r = self.thread.join().unwrap();
        assert!(!self.socket.exists(), "Socket bleibt nicht liegen");
        r
    }
}

fn seconds(n: usize) -> Vec<i16> {
    vec![2000; n * 16_000]
}

const PATIENT: Duration = Duration::from_secs(20);

#[test]
fn dictation_round_trip_over_a_private_socket() {
    let r = run(seconds(2), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("Hallo Welt"))));
    assert_eq!(std::fs::metadata(&r.socket).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(std::fs::metadata(r.socket.parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
    assert_eq!(r.ask("start")["state"], "recording");
    assert_eq!(r.ask("start")["error"]["code"], "recording");
    assert_eq!(r.ask("status")["state"], "recording");
    let v = r.ask("stop");
    assert_eq!((v["text"].as_str(), v["seconds"].as_f64()), (Some("Hallo Welt"), Some(2.0)), "{v}");
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["Hallo Welt"]);
    assert!(r.pending().is_empty());
    assert_eq!(r.ask("stop")["error"]["code"], "not_recording");
    assert_eq!(r.ask("quatsch")["error"]["code"], "bad_request");
    assert!(matches!(r.end(), Ok(End::Stopped)));
}

#[test]
fn second_daemon_is_refused_and_a_dead_socket_is_replaced() {
    let r = run(vec![], Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    let services = || Services {
        recordings: PathBuf::new(),
        load_engine: Box::new(|| Ok(Arc::new(MockAsr::text("x")))),
        capture: Box::new(|_| Err("".into())),
        post: Box::new(str::to_string),
        injector: Box::new(Screen::default()),
        notify: Box::new(|_| ()),
        patience: PATIENT,
    };
    assert!(matches!(Daemon::bind(&r.socket, services()), Err(DaemonError::AlreadyRunning(_))));
    let dead = r.dir.path().join("dead.sock");
    drop(std::os::unix::net::UnixListener::bind(&dead).unwrap());
    assert!(Daemon::bind(&dead, services()).is_ok());
    r.end().unwrap();
}

/// Text hängt von den Samples ab: verrät jeden anders gesetzten Schnitt
struct Fingerprint(Mutex<Vec<usize>>);
impl AsrEngine for Fingerprint {
    fn name(&self) -> String {
        "fingerprint".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        self.0.lock().unwrap().push(s.len());
        Ok(format!("{}:{:.0}", s.len(), s.iter().map(|x| x.abs()).sum::<f32>()))
    }
    fn max_segment_seconds(&self) -> Option<f32> {
        Some(10.0)
    }
}

#[test]
fn long_dictation_is_recognized_while_speaking_with_identical_text() {
    // 47 s „Sprache“ mit Pausen an unregelmäßigen Stellen
    let mut pcm: Vec<i16> = (0..47 * 16_000).map(|i| ((i % 9973 * 7919) % 9000) as i16 - 4500).collect();
    for pause in [8.3, 17.1, 24.9, 33.3, 41.7] {
        let at = (pause * 16_000.0) as usize;
        pcm[at..at + 5000].fill(3);
    }
    let offline = transcribe_long(&Fingerprint(Mutex::default()), &tell_core::wav::to_f32(&pcm), 16_000).unwrap();
    let asr = Arc::new(Fingerprint(Mutex::default()));
    let engine = asr.clone();
    let r = run(pcm, Screen::default(), PATIENT, move || Ok(engine));
    while r.ask("status")["model"] != "ready" {}
    r.ask("start");
    let early = || asr.0.lock().unwrap().len() - 1; // ohne Aufwärm-Durchgang
    for _ in 0..500 {
        if early() >= 4 { break }
        std::thread::sleep(Duration::from_millis(10));
    }
    let before = early();
    assert!(before >= 4, "nur {before} Stücke vor dem Loslassen");
    assert_eq!(r.ask("stop")["text"].as_str(), Some(offline.as_str()));
    assert_eq!(early(), offline.split(' ').count(), "kein Stück zweimal erkannt");
    r.end().unwrap();
}

#[test]
fn dictation_started_while_the_model_loads_is_kept() {
    let r = run(seconds(1), Screen::default(), PATIENT, || {
        std::thread::sleep(Duration::from_millis(400));
        Ok(Arc::new(MockAsr::text("früh gesprochen")))
    });
    assert_eq!(r.ask("status")["model"], "loading");
    r.ask("start");
    assert_eq!(r.ask("stop")["text"], "früh gesprochen");
    r.end().unwrap();
}

#[test]
fn every_failure_keeps_the_recording_and_tells_the_user() {
    let failures: [(&str, fn() -> Result<Engine, AsrError>); 3] = [
        ("transcribe_failed", || Err(AsrError::ModelMissing("encoder.onnx".into()))),
        ("transcribe_failed", || Ok(Arc::new(MockAsr::scripted(vec![Ok("".into()), Err("kaputt".into())])))),
        ("nothing_recognized", || Ok(Arc::new(MockAsr::text("")))),
    ];
    for (code, load) in failures {
        let r = run(seconds(1), Screen::default(), PATIENT, load);
        r.ask("start");
        let v = r.ask("stop");
        assert_eq!(v["error"]["code"], code, "{v}");
        assert_eq!(r.pending(), [(SessionState::Recorded, None)]);
        assert!(r.screen.hints.lock().unwrap().iter().any(|h| h.contains("gesichert")));
        r.end().unwrap();
    }
}

#[test]
fn refused_paste_keeps_text_and_recording() {
    let r = run(seconds(1), Screen { refuse: true, ..Default::default() }, PATIENT, || Ok(Arc::new(MockAsr::text("wichtig"))));
    r.ask("start");
    let v = r.ask("stop");
    assert_eq!((v["error"]["code"].as_str(), v["text"].as_str()), (Some("not_pasted"), Some("wichtig")));
    assert_eq!(v["error"]["message"], "liegt in der Zwischenablage");
    assert_eq!(r.pending(), [(SessionState::Transcribed, Some("wichtig".into()))]);
    r.end().unwrap();
}

/// Hängt an jedem Ton (Stille fürs Aufwärmen geht durch)
struct Hangs;

impl AsrEngine for Hangs {
    fn name(&self) -> String {
        "hängt".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        if s.iter().any(|x| *x != 0.0) {
            std::thread::sleep(Duration::from_secs(3600));
        }
        Ok(String::new())
    }
}

#[test]
fn hanging_recognition_ends_the_daemon_with_the_recording_saved() {
    let r = run(seconds(1), Screen::default(), Duration::from_millis(100), || Ok(Arc::new(Hangs)));
    r.ask("start");
    assert_eq!(r.ask("stop")["error"]["code"], "hung");
    assert_eq!(r.pending(), [(SessionState::Recorded, None)]);
    let recordings = r.dir.path().join("recordings");
    assert!(matches!(r.thread.join().unwrap(), Err(DaemonError::Hung)));
    // vor dem Ende in Quarantäne, auch wenn die Antwort schon vorher kam: der Neustart stößt sie nicht wieder an
    assert!(RecordingStore::new(&recordings).pending()[0].quarantined);
}

#[test]
fn a_hang_that_cannot_be_quarantined_stops_the_daemon_without_a_restart_loop() {
    let r = run(seconds(1), Screen::default(), Duration::from_millis(100), || Ok(Arc::new(Hangs)));
    r.ask("start");
    // Speicher voll, nachgestellt ohne root: an Markierung und Ausweichnamen liegt je ein Ordner, beides scheitert
    let recordings = r.dir.path().join("recordings");
    let part = std::fs::read_dir(&recordings).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).find(|n| n.ends_with(".wav.part")).unwrap();
    let id = part.trim_end_matches(".wav.part");
    for blocked in [format!("{id}.quarantine"), format!("{id}.hang.wav")] {
        std::fs::create_dir_all(recordings.join(blocked).join("x")).unwrap();
    }
    assert_eq!(r.ask("stop")["error"]["code"], "hung");
    // die Antwort kann vor der Zustellung kommen (gleiche Zeitgrenze); der Dienst wartet aber auf deren Ergebnis
    let end = r.thread.join().unwrap();
    assert!(r.screen.hints.lock().unwrap().iter().any(|h| h.contains("Speicher voll") && h.contains("tell recover")), "ehrlich gemeldet");
    assert_eq!(RecordingStore::new(&recordings).pending().into_iter().map(|p| (p.state, p.quarantined)).collect::<Vec<_>>(), [(SessionState::Recorded, false)], "Audio bleibt");
    assert!(matches!(end, Err(DaemonError::Stuck)), "{end:?}");
    // systemd startet bei genau diesem Code nicht neu: der nächste Start stieße dieselbe Aufnahme wieder an
    assert_eq!(end.unwrap_err().exit_code(), tell_core::daemon::NO_RESTART_EXIT);
    let unit = include_str!("../../linux/share/tell.service");
    assert!(unit.lines().any(|l| l == format!("RestartPreventExitStatus={}", tell_core::daemon::NO_RESTART_EXIT)), "{unit}");
    assert_eq!(DaemonError::Hung.exit_code(), 1, "ein normaler Hänger startet weiter neu");
}

#[test]
fn silent_or_dead_microphone_is_reported_and_a_tap_is_ignored() {
    let r = run(vec![], Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    r.ask("start");
    assert_eq!(r.ask("stop")["text"], "", "Antippen ist kein Fehler");
    r.ask("start");
    std::thread::sleep(Duration::from_millis(1100));
    assert_eq!(r.ask("stop")["error"]["message"], "Das Mikrofon liefert keinen Ton");
    assert!(r.pending().is_empty());
    r.end().unwrap();
}

#[test]
fn pre_roll_alone_is_still_a_tap_but_belongs_to_a_real_dictation() {
    let pre = 4800u64; // 300 ms Vorpuffer
    let mut tap = vec![500i16; pre as usize];
    tap.extend(vec![500i16; 800]); // 50 ms gehalten
    let r = run_with_pre_roll(tap, pre, Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("darf nicht kommen"))));
    r.ask("start");
    assert_eq!(r.ask("stop")["text"], "", "300 ms Vorpuffer machen aus einem Antippen kein Diktat");
    assert!(r.pending().is_empty() && r.screen.pasted.lock().unwrap().is_empty());
    r.end().unwrap();

    let mut spoken = vec![500i16; pre as usize];
    spoken.extend(seconds(2));
    let r = run_with_pre_roll(spoken, pre, Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("Erste Silbe da"))));
    r.ask("start");
    let v = r.ask("stop");
    assert_eq!((v["text"].as_str(), v["seconds"].as_f64()), (Some("Erste Silbe da"), Some(2.3)), "Vorpuffer gehört zur Aufnahme: {v}");
    r.end().unwrap();
}

#[test]
fn shutdown_while_recording_saves_the_audio() {
    let r = run(seconds(3), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    r.ask("start");
    let store = RecordingStore::new(r.dir.path().join("recordings"));
    r.stopper.stop();
    r.thread.join().unwrap().unwrap();
    let pending = store.pending();
    assert_eq!((pending.len(), pending[0].seconds), (1, 3.0));
}

#[test]
fn push_to_talk_keeps_back_to_back_dictations_in_order() {
    let replies = (1..=6).map(|i| Ok(format!("Satz {i}"))).collect::<Vec<_>>();
    let r = run(seconds(1), Screen::default(), PATIENT, move || Ok(Arc::new(MockAsr::scripted(replies))));
    while r.ask("status")["model"] != "ready" {} // Aufwärmen verbraucht „Satz 1“
    for _ in 0..5 {
        for pressed in [true, false] {
            r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed, cancelled: false }).unwrap();
        }
    }
    for _ in 0..500 {
        if r.screen.pasted.lock().unwrap().len() == 5 { break }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["Satz 2", "Satz 3", "Satz 4", "Satz 5", "Satz 6"]);
    r.end().unwrap();
}

#[test]
fn full_disk_ends_the_recording_and_keeps_what_was_saved() {
    // echter Schreibfehler: Dateien über 2 MB (62 s) lehnt der Kern ab, alle anderen Tests bleiben darunter
    const LIMIT: u64 = 2_000_000;
    unsafe {
        libc::signal(libc::SIGXFSZ, libc::SIG_IGN);
        let mut l: libc::rlimit = std::mem::zeroed();
        libc::getrlimit(libc::RLIMIT_FSIZE, &mut l);
        l.rlim_cur = LIMIT as _;
        assert_eq!(libc::setrlimit(libc::RLIMIT_FSIZE, &l), 0);
    }
    let r = run(seconds(70), Screen { refuse: true, ..Default::default() }, PATIENT, || Ok(Arc::new(MockAsr::text("bis hierhin"))));
    r.ask("start");
    // niemand lässt los: die Aufnahme endet von selbst und wird trotzdem erkannt
    let store = RecordingStore::new(r.dir.path().join("recordings"));
    for _ in 0..500 {
        if store.pending().iter().any(|p| p.text.is_some()) { break }
        std::thread::sleep(Duration::from_millis(10));
    }
    let p = store.pending().remove(0);
    assert_eq!((p.partial, p.text.as_deref()), (true, Some("bis hierhin")));
    assert_eq!(tell_core::wav::read_pcm16(&p.wav).unwrap().samples.len() as u64, (LIMIT - 44) / 2);
    assert!(r.screen.hints.lock().unwrap()[0].contains("nicht weiter speichern"));
    assert_eq!(r.ask("stop")["error"]["code"], "not_recording");
    r.end().unwrap();
}

#[test]
fn restart_waits_for_the_running_dictation() {
    let r = run(seconds(1), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("noch fertig"))));
    r.ask("start");
    assert_eq!(r.ask("restart")["restarting"], false);
    assert_eq!(r.ask("status")["state"], "recording");
    assert_eq!(r.ask("stop")["text"], "noch fertig", "die Antwort kommt noch an");
    assert_eq!(r.thread.join().unwrap().unwrap(), End::Restart);
    // im Leerlauf sofort; ein Beenden von außen hebt den Neustart auf
    let r = run(vec![], Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    assert_eq!(r.ask("restart")["restarting"], true);
    assert_eq!(r.thread.join().unwrap().unwrap(), End::Restart);
    let r = run(vec![], Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    r.ask("start");
    r.ask("restart");
    assert_eq!(r.end().unwrap(), End::Stopped);
}

#[test]
fn a_dictation_racing_the_restart_arrives_or_is_refused() {
    for i in 0..40 {
        let r = run(seconds(1), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("da"))));
        let socket = r.socket.clone();
        let speaker = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_micros(i * 10));
            let started = request(&socket, "start").is_ok_and(|v| v["ok"] == true);
            if started {
                assert_eq!(request(&socket, "stop").unwrap()["text"], "da");
            }
            started
        });
        r.ask("restart");
        let started = speaker.join().unwrap();
        assert_eq!(r.thread.join().unwrap().unwrap(), End::Restart);
        assert_eq!(r.screen.pasted.lock().unwrap().len(), started as usize);
        assert!(RecordingStore::new(r.dir.path().join("recordings")).recover().unwrap().is_empty());
    }
}

#[test]
fn stalled_clients_are_capped_and_thrown_out() {
    let r = run(vec![], Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    let stalled: Vec<_> = (0..16).map(|_| std::os::unix::net::UnixStream::connect(&r.socket).unwrap()).collect();
    assert_eq!(r.ask("status")["error"]["code"], "busy");
    std::thread::sleep(Duration::from_millis(5500));
    assert_eq!(r.ask("status")["ok"], true, "stumme Verbindungen blockieren nicht dauerhaft");
    drop(stalled);
    r.end().unwrap();
}

fn eventually(what: &str, check: impl Fn() -> bool) {
    for _ in 0..500 {
        if check() {
            return;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    panic!("nicht eingetreten: {what}");
}

#[test]
fn recordings_left_from_before_the_start_are_transcribed_but_never_pasted() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path().join("recordings"));
    let mut rec = store.start(16_000).unwrap();
    rec.write_block(&seconds(1)).unwrap();
    let old = rec.finish().unwrap();
    let r = run_in(dir, vec![], 0, Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("von gestern"))));
    eventually("Rückstand erkannt", || r.pending() == [(SessionState::Transcribed, Some("von gestern".into()))]);
    assert!(r.screen.pasted.lock().unwrap().is_empty(), "nie in ein Fenster, das gerade zufällig vorn ist");
    eventually("Hinweis", || r.screen.hints.lock().unwrap().iter().any(|h| h.contains("tell recover")));

    // `tell recover --transcribe` über den Dienst: Text bleibt, die Aufnahme gilt als erledigt
    let v = request_json(&r.socket, &serde_json::json!({"cmd": "recover"})).unwrap();
    assert_eq!((v["count"].as_u64(), v["sessions"][0]["text"].as_str()), (Some(1), Some("von gestern")), "{v}");
    assert!(r.pending().is_empty());
    assert!(old.done_path().exists() && old.text_path().exists());
    assert!(r.screen.pasted.lock().unwrap().is_empty());
    r.end().unwrap();
}

#[test]
fn a_hotkey_that_became_a_combination_discards_the_recording() {
    let r = run(seconds(2), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("AltGr+Q"))));
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false }).unwrap();
    eventually("Aufnahme läuft", || r.ask("status")["state"] == "recording");
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: true }).unwrap();
    eventually("Aufnahme verworfen", || r.ask("status")["state"] == "idle");
    std::thread::sleep(Duration::from_millis(200));
    assert!(r.screen.pasted.lock().unwrap().is_empty());
    assert!(r.pending().is_empty());
    let left = std::fs::read_dir(r.dir.path().join("recordings")).unwrap().count();
    assert_eq!(left, 0, "keine Datei bleibt liegen");
    r.end().unwrap();
}

#[test]
fn a_rejected_hotkey_press_never_stops_or_discards_another_recording() {
    let r = run(seconds(2), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("läuft weiter"))));
    let first = r.ask("start");
    let id = first["recording_id"].as_u64().expect("start meldet die Nummer der Aufnahme");
    // Die zweite Taste wurde abgelehnt (es läuft schon eine Aufnahme per Socket): Loslassen und Abbrechen dürfen nichts treffen
    r.keys.send(HotkeyEvent { trigger: TriggerId::Secondary, pressed: true, cancelled: false }).unwrap();
    r.keys.send(HotkeyEvent { trigger: TriggerId::Secondary, pressed: false, cancelled: true }).unwrap();
    r.keys.send(HotkeyEvent { trigger: TriggerId::Secondary, pressed: true, cancelled: false }).unwrap();
    r.keys.send(HotkeyEvent { trigger: TriggerId::Secondary, pressed: false, cancelled: false }).unwrap();
    // ein weiterer, später Befehl desselben Threads: danach sind alle Tasten sicher abgearbeitet
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: true }).unwrap();
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(r.ask("status")["state"], "recording", "die fremde Aufnahme läuft weiter");
    assert!(r.screen.pasted.lock().unwrap().is_empty());
    let v = r.ask("stop");
    assert_eq!(v["text"], "läuft weiter", "{v}");
    // jede Aufnahme bekommt eine neue Nummer
    let second = r.ask("start");
    assert!(second["recording_id"].as_u64().unwrap() > id);
    r.ask("stop");
    r.end().unwrap();
}

/// Braucht für jedes hörbare Stück etwas länger, als die Zeitgrenze eines hinten eingereihten Diktats ab dem Einreihen hergäbe
struct SlowSpeech;

impl AsrEngine for SlowSpeech {
    fn name(&self) -> String {
        "langsam".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        if s.iter().any(|x| *x != 0.0) {
            std::thread::sleep(Duration::from_millis(1500));
        }
        Ok("fertig".into())
    }
}

#[test]
fn a_short_dictation_queued_behind_slow_ones_is_not_called_hung() {
    // je Diktat 1 s Audio: Grenze 0,5 s + 2 · 1 s = 2,5 s; das dritte wartet ~3 s in der Reihe und braucht dann selbst 1,5 s
    let r = run(seconds(1), Screen::default(), Duration::from_millis(500), || Ok(Arc::new(SlowSpeech)));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    for _ in 0..3 {
        for pressed in [true, false] {
            r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed, cancelled: false }).unwrap();
        }
    }
    for _ in 0..1500 {
        if r.screen.pasted.lock().unwrap().len() == 3 {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(r.screen.pasted.lock().unwrap().len(), 3, "{:?}", r.screen.hints.lock().unwrap());
    assert!(r.screen.hints.lock().unwrap().iter().all(|h| !h.contains("hängt")), "gesunder Dienst wird nicht beendet");
    // Der Text steht schon im Feld, bevor der Dienst das Diktat fertig verbucht hat
    eventually("wieder im Leerlauf", || r.ask("status")["state"] == "idle");
    assert!(matches!(r.end(), Ok(End::Stopped)));
}
