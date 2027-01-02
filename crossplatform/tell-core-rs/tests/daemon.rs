//! Diktat-Dienst über den echten Unix-Socket; Mikrofon, Modell und Einfügen sind ersetzt.
#![cfg(unix)]

use serde_json::Value;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;
use tell_core::asr::{transcribe_long, AsrEngine, AsrError, LanguageSelection, MockAsr};
use tell_core::daemon::{request, request_json, Daemon, DaemonError, End, Engine, Services, Started, StopCapture, Stopper};
use tell_core::platform::{CmdOutput, HotkeyBackend, HotkeyEvent, InjectError, ScriptedRunner, TextInjector, TriggerId};
use tell_core::recorder::{RecordingStore, SessionState};

#[derive(Clone, Default)]
struct Screen {
    pasted: Arc<Mutex<Vec<String>>>,
    hints: Arc<Mutex<Vec<String>>>,
    escape_backend: Option<(HotkeyBackend, Arc<ScriptedRunner>)>,
    refuse: bool,
    /// Wie `refuse`, während des Laufs umschaltbar
    broken: Arc<AtomicBool>,
    /// Einfügen zählt sich hier an und wartet dann auf die Sperre
    begun: Arc<AtomicUsize>,
    gate: Arc<Mutex<()>>,
}

impl TextInjector for Screen {
    fn name(&self) -> &'static str {
        "test"
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        self.begun.fetch_add(1, Ordering::SeqCst);
        let _open = self.gate.lock().unwrap();
        if self.refuse || self.broken.load(Ordering::SeqCst) {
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
    if let Some((backend, runner)) = &screen.escape_backend {
        d.set_escape_backend(backend.clone(), runner.clone());
    }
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
    fn pending_ids(&self) -> Vec<String> {
        RecordingStore::new(self.dir.path().join("recordings")).pending().into_iter().map(|p| p.id).collect()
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

/// Setzt `RLIMIT_FSIZE` für einen Test und stellt das Prozesslimit beim Verlassen (auch per Panic-Unwind) wieder her.
struct FsizeGuard(libc::rlimit);

impl FsizeGuard {
    fn set(bytes: u64) -> Self {
        unsafe {
            libc::signal(libc::SIGXFSZ, libc::SIG_IGN);
            let mut old: libc::rlimit = std::mem::zeroed();
            assert_eq!(libc::getrlimit(libc::RLIMIT_FSIZE, &mut old), 0);
            let mut limit = old;
            limit.rlim_cur = bytes as _;
            assert_eq!(libc::setrlimit(libc::RLIMIT_FSIZE, &limit), 0);
            Self(old)
        }
    }
}

impl Drop for FsizeGuard {
    fn drop(&mut self) {
        unsafe {
            libc::setrlimit(libc::RLIMIT_FSIZE, &self.0);
        }
    }
}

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
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    r.ask("start");
    let early = || asr.0.lock().unwrap().len().saturating_sub(1); // ohne Aufwärm-Durchgang
    eventually("mindestens 4 Stücke vor dem Loslassen", || early() >= 4);
    let before = early();
    assert!(before >= 4, "nur {before} Stücke vor dem Loslassen");
    assert_eq!(r.ask("stop")["text"].as_str(), Some(offline.as_str()));
    // Die spekulative Pausen-Voraberkennung darf zusätzlich laufen; die Ausgabe bleibt identisch
    assert!(early() >= offline.split(' ').count(), "alle Endstücke erkannt: {}", early());
    r.end().unwrap();
}

#[test]
fn dictation_started_while_the_model_loads_is_kept() {
    // Das Modell wartet kontrolliert auf die Freigabe: der Status ist deterministisch "loading", egal wie langsam der Rechner ist.
    let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
    let r = run(seconds(1), Screen::default(), PATIENT, move || {
        release_rx.recv_timeout(PATIENT).expect("Freigabe für das Modell");
        Ok(Arc::new(MockAsr::text("früh gesprochen")))
    });
    assert_eq!(r.ask("status")["model"], "loading");
    assert_eq!(r.ask("start")["state"], "recording", "Diktat startet schon während das Modell lädt");
    release_tx.send(()).unwrap();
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

/// Zwei Sätze mit Pause: ganz erkannt fehlt der zweite, einzeln kommen beide. `hang` hängt am zweiten Stück.
struct Loses {
    whole: &'static str,
    languages: &'static str,
    hang: bool,
}
const TWO_SENTENCES: usize = 8 * 16_000;
fn two_sentences() -> Vec<i16> {
    let mut pcm = vec![2000; TWO_SENTENCES];
    pcm[56_000..72_000].fill(0);
    pcm
}
impl AsrEngine for Loses {
    fn name(&self) -> String {
        "verliert einen Satz".into()
    }
    fn languages(&self) -> LanguageSelection {
        LanguageSelection::parse(self.languages)
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        if s.iter().all(|x| *x == 0.0) {
            return Ok(String::new()); // Aufwärmen
        }
        if s.len() == TWO_SENTENCES {
            return Ok(self.whole.into());
        }
        let second = s[0] == 0.0;
        if second && self.hang {
            std::thread::sleep(Duration::from_secs(3600));
        }
        Ok(if second { "Please send me the file." } else { "Ich komme morgen." }.into())
    }
}

#[test]
fn a_sentence_lost_at_a_language_switch_comes_back_from_the_second_run() {
    let r = run(two_sentences(), Screen::default(), PATIENT, || Ok(Arc::new(Loses { whole: "Ich komme morgen.", languages: "de,en", hang: false })));
    r.ask("start");
    assert_eq!(r.ask("stop")["text"], "Ich komme morgen. Please send me the file.");
    assert!(r.pending().is_empty());
    r.end().unwrap();
}

#[test]
fn a_hanging_second_run_delivers_the_first_text_and_restarts_the_engine() {
    let r = run(two_sentences(), Screen::default(), Duration::from_millis(400), || Ok(Arc::new(Loses { whole: "Ich komme morgen.", languages: "de,en", hang: true })));
    r.ask("start");
    r.ask("stop");
    let recordings = r.dir.path().join("recordings");
    assert!(matches!(r.thread.join().unwrap(), Err(DaemonError::Hung)));
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["Ich komme morgen."]);
    assert!(RecordingStore::new(&recordings).pending().is_empty(), "zugestellt, nicht in Quarantäne");
}

#[test]
fn foreign_script_is_reported_as_not_understood_and_never_pasted() {
    let r = run(two_sentences(), Screen::default(), PATIENT, || Ok(Arc::new(Loses { whole: "うん。", languages: "de,en", hang: false })));
    r.ask("start");
    let v = r.ask("stop");
    assert_eq!(v["error"]["code"], "not_understood", "{v}");
    assert!(r.screen.pasted.lock().unwrap().is_empty());
    assert_eq!(r.pending(), [(SessionState::Recorded, None)]);
    assert!(r.screen.hints.lock().unwrap().iter().any(|h| h.contains("Nicht verstanden") && h.contains("gesichert")));
    r.end().unwrap();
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
    assert!(r.screen.hints.lock().unwrap().iter().any(|h| h.contains("Speicher voll") && h.contains("gesichert") && !h.contains("tell recover")), "ehrlich gemeldet");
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
    eventually("Modell bereit", || r.ask("status")["model"] == "ready"); // Aufwärmen verbraucht „Satz 1“
    for _ in 0..5 {
        for pressed in [true, false] {
            r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed, cancelled: false }).unwrap();
        }
    }
    eventually("alle fünf Diktate in Reihenfolge eingefügt", || r.screen.pasted.lock().unwrap().len() == 5);
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["Satz 2", "Satz 3", "Satz 4", "Satz 5", "Satz 6"]);
    r.end().unwrap();
}

#[test]
fn full_disk_ends_the_recording_and_keeps_what_was_saved() {
    // echter Schreibfehler: Dateien über 2 MB (62 s) lehnt der Kern ab, alle anderen Tests bleiben darunter
    const LIMIT: u64 = 2_000_000;
    let _limit = FsizeGuard::set(LIMIT);
    let r = run(seconds(70), Screen { refuse: true, ..Default::default() }, PATIENT, || Ok(Arc::new(MockAsr::text("bis hierhin"))));
    r.ask("start");
    // niemand lässt los: die Aufnahme endet von selbst und wird trotzdem erkannt
    let store = RecordingStore::new(r.dir.path().join("recordings"));
    eventually("Teilaufnahme nach Schreibfehler erkannt", || store.pending().iter().any(|p| p.text.is_some()));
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
    // Der Annahme-Thread kann hinter den 16 Verbindungen zurückliegen: warten, bis alle belegt und die Kappe greift.
    eventually("16 stumme Verbindungen belegen die Kappe", || r.ask("status")["error"]["code"] == "busy");
    assert_eq!(r.ask("status")["error"]["code"], "busy");
    eventually("stumme Verbindungen werden nach dem Lese-Timeout verworfen", || r.ask("status")["ok"] == true);
    assert_eq!(r.ask("status")["ok"], true, "stumme Verbindungen blockieren nicht dauerhaft");
    drop(stalled);
    r.end().unwrap();
}

fn eventually(what: &str, check: impl Fn() -> bool) {
    let deadline = std::time::Instant::now() + PATIENT;
    loop {
        if check() {
            return;
        }
        if std::time::Instant::now() >= deadline {
            panic!("nicht eingetreten: {what}");
        }
        std::thread::sleep(Duration::from_millis(10));
    }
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
    eventually("Hinweis", || r.screen.hints.lock().unwrap().iter().any(|h| h.contains("gesichert") && h.contains("Verlauf")));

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
    // Idle is published before the microphone stops and the recorder discards its file.
    eventually("keine Datei bleibt liegen", || {
        std::fs::read_dir(r.dir.path().join("recordings")).unwrap().next().is_none()
    });
    assert!(r.screen.pasted.lock().unwrap().is_empty());
    assert!(r.pending().is_empty());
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
    eventually("alle drei Diktate eingefügt", || r.screen.pasted.lock().unwrap().len() == 3);
    assert_eq!(r.screen.pasted.lock().unwrap().len(), 3, "{:?}", r.screen.hints.lock().unwrap());
    assert!(r.screen.hints.lock().unwrap().iter().all(|h| !h.contains("hängt")), "gesunder Dienst wird nicht beendet");
    // Der Text steht schon im Feld, bevor der Dienst das Diktat fertig verbucht hat
    eventually("wieder im Leerlauf", || r.ask("status")["state"] == "idle");
    assert!(matches!(r.end(), Ok(End::Stopped)));
}

#[test]
fn watch_throttles_level_updates_to_30hz_while_forwarding_state_transitions_immediately() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    use std::sync::atomic::{AtomicBool, Ordering};

    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("run/tell.sock");
    let stop_flag = Arc::new(AtomicBool::new(false));
    let capture_stop = stop_flag.clone();
    // Die Capture-Schleife startet erst, wenn der Test das Aufnahmesignal gibt, und meldet, wenn alle Blöcke geliefert sind.
    let (go_tx, go_rx) = std::sync::mpsc::channel::<()>();
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let go_rx = Arc::new(Mutex::new(Some(go_rx)));
    let done_tx = Arc::new(Mutex::new(done_tx));
    let d = Daemon::bind(&socket, Services {
        recordings: dir.path().join("recordings"),
        load_engine: Box::new(|| Ok(Arc::new(MockAsr::text("gedrosselt")))),
        capture: Box::new(move |mut on_block| {
            capture_stop.store(false, Ordering::SeqCst);
            let flag = capture_stop.clone();
            let go = go_rx.clone();
            let done = done_tx.clone();
            let t = std::thread::spawn(move || {
                let rx = go.lock().unwrap_or_else(|p| p.into_inner()).take();
                if let Some(rx) = rx {
                    let _ = rx.recv_timeout(Duration::from_secs(10));
                }
                let block = vec![2000i16; 320]; // 20 ms
                let start = std::time::Instant::now();
                for i in 0..25u64 {
                    if flag.load(Ordering::SeqCst) {
                        break;
                    }
                    // Absolute 100-Hz-Taktung (10 ms je Block); unter Last werden fällige Blöcke gebündelt nachgeliefert,
                    // statt den Test künstlich in die Länge zu ziehen.
                    let due = start + Duration::from_millis(i * 10);
                    if let Some(wait) = due.checked_duration_since(std::time::Instant::now()) {
                        std::thread::sleep(wait);
                    }
                    if flag.load(Ordering::SeqCst) {
                        break;
                    }
                    on_block(&block);
                }
                let _ = done.lock().unwrap_or_else(|p| p.into_inner()).send(());
            });
            let flag = capture_stop.clone();
            let stop: StopCapture = Box::new(move || {
                flag.store(true, Ordering::SeqCst);
                t.join().map_err(|_| "weg".into())
            });
            Ok(Started { stop, pre_roll: 0 })
        }),
        post: Box::new(|raw| raw.to_string()),
        injector: Box::new(Screen::default()),
        notify: Box::new(|_| ()),
        patience: PATIENT,
    })
    .unwrap();
    let stopper = d.stopper();
    let daemon_thread = std::thread::spawn(move || d.run());
    eventually("Modell bereit", || request(&socket, "status").unwrap()["model"] == "ready");

    // Watch-Verbindung öffnen und alle gesendeten Zeilen sammeln
    let watch_sock = socket.clone();
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let watcher = std::thread::spawn(move || {
        let mut stream = UnixStream::connect(&watch_sock).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        writeln!(stream, "{{\"cmd\":\"watch\"}}").unwrap();
        let mut reader = BufReader::new(stream);
        let mut events = Vec::new();
        let mut line = String::new();
        while reader.read_line(&mut line).unwrap_or(0) > 0 {
            let v: Value = serde_json::from_str(&line).unwrap();
            if events.is_empty() {
                let _ = ready_tx.send(());
            }
            let done = events.iter().any(|e: &Value| e["state"] == "recording") && v["state"] == "idle";
            events.push(v);
            line.clear();
            if done {
                break;
            }
        }
        events
    });
    ready_rx.recv_timeout(Duration::from_secs(2)).unwrap();

    assert_eq!(request(&socket, "start").unwrap()["state"], "recording");
    go_tx.send(()).unwrap();
    done_rx.recv_timeout(Duration::from_secs(10)).expect("Capture-Blöcke geliefert");
    assert_eq!(request(&socket, "stop").unwrap()["text"], "gedrosselt");

    let events = watcher.join().unwrap();
    let recording_events: Vec<&Value> = events.iter().filter(|e| e["state"] == "recording").collect();
    // 25 Blöcke in ~250 ms bei 100 Hz; mit ≥33 ms Drossel (~30 Hz) deutlich weniger als 25 Events (max ~10 inkl. Start-Event)
    assert!(recording_events.len() >= 2, "Pegel-Updates müssen ankommen: {}", recording_events.len());
    assert!(recording_events.len() <= 12, "Pegel-Updates müssen auf ~30 Hz gedrosselt sein: {}", recording_events.len());
    assert!(events.iter().any(|e| e["state"] == "idle" && e["level"] == 0.0), "Zustandswechsel zurück auf idle sofort gemeldet");

    stopper.stop();
    daemon_thread.join().unwrap().unwrap();
}


#[test]
fn duplicate_press_on_the_same_trigger_does_not_lose_the_release() {
    let r = run(seconds(1), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("einmal"))));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false }).unwrap();
    eventually("Aufnahme läuft", || r.ask("status")["state"] == "recording");
    // zweiter Press derselben aktiven Bindung (Tastenwiederholung): ignorieren, nicht die Zuordnung verlieren
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false }).unwrap();
    std::thread::sleep(Duration::from_millis(80));
    assert_eq!(r.ask("status")["state"], "recording");
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: false }).unwrap();
    eventually("einmal eingefügt", || r.screen.pasted.lock().unwrap().len() == 1);
    eventually("wieder im Leerlauf", || r.ask("status")["state"] == "idle");
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["einmal"]);
    r.end().unwrap();
}

#[test]
fn short_real_answer_after_the_key_press_is_not_swallowed_by_the_pre_roll() {
    let pre = 4800u64; // 300 ms Vorpuffer
    let mut pcm = vec![500i16; pre as usize];
    pcm.extend(vec![500i16; 3200]); // 200 ms „Ja“ nach dem Tastendruck
    let r = run_with_pre_roll(pcm, pre, Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("Ja"))));
    r.ask("start");
    let v = r.ask("stop");
    assert_eq!((v["text"].as_str(), v["seconds"].as_f64()), (Some("Ja"), Some(0.5)), "{v}");
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["Ja"]);
    r.end().unwrap();
}

#[test]
fn long_altgr_cancel_rescues_speech_locally_without_pasting() {
    let r = run(seconds(2), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("gerettet"))));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: true, cancelled: false }).unwrap();
    eventually("Aufnahme läuft", || r.ask("status")["state"] == "recording");
    std::thread::sleep(Duration::from_millis(1100));
    r.keys.send(HotkeyEvent { trigger: TriggerId::Primary, pressed: false, cancelled: true }).unwrap();
    eventually("lokal erkannt", || r.pending() == [(SessionState::Transcribed, Some("gerettet".into()))]);
    assert!(r.screen.pasted.lock().unwrap().is_empty(), "nie automatisch eingefügt");
    r.end().unwrap();
}

#[test]
fn a_125ms_microphone_failure_fragment_is_kept_as_partial_and_not_pasted() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("run/tell.sock");
    let hints: Arc<Mutex<Vec<String>>> = Arc::default();
    let h = hints.clone();
    let d = Daemon::bind(&socket, Services {
        recordings: dir.path().join("recordings"),
        load_engine: Box::new(|| Ok(Arc::new(MockAsr::text("fragment")))),
        capture: Box::new(move |mut on_block| {
            let t = std::thread::spawn(move || {
                on_block(&vec![1500i16; 2000]); // 125 ms
            });
            let stop: StopCapture = Box::new(move || {
                let _ = t.join();
                Err("USB-Mikrofon getrennt".into())
            });
            Ok(stop.into())
        }),
        post: Box::new(|raw| raw.to_string()),
        injector: Box::new(Screen::default()),
        notify: Box::new(move |m| h.lock().unwrap().push(m.into())),
        patience: PATIENT,
    })
    .unwrap();
    let stopper = d.stopper();
    let thread = std::thread::spawn(move || d.run());
    eventually("Modell bereit", || request(&socket, "status").unwrap()["model"] == "ready");
    assert_eq!(request(&socket, "start").unwrap()["state"], "recording");
    let v = request(&socket, "stop").unwrap();
    assert_eq!(v["error"]["code"], "not_pasted", "{v}");
    assert_eq!((v["partial"].as_bool(), v["text"].as_str()), (Some(true), Some("fragment")), "{v}");
    let store = RecordingStore::new(dir.path().join("recordings"));
    let pending = store.pending();
    assert_eq!(pending.len(), 1);
    assert_eq!((pending[0].partial, pending[0].text.as_deref()), (true, Some("fragment")));
    assert!(hints.lock().unwrap().iter().any(|x| x.contains("Mikrofon")));
    stopper.stop();
    thread.join().unwrap().unwrap();
}

#[test]
fn unexpected_audio_reader_eof_is_reported_immediately_and_marked_partial() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("run/tell.sock");
    let hints: Arc<Mutex<Vec<String>>> = Arc::default();
    let h = hints.clone();
    let d = Daemon::bind(&socket, Services {
        recordings: dir.path().join("recordings"),
        load_engine: Box::new(|| Ok(Arc::new(MockAsr::text("bis EOF")))),
        capture: Box::new(move |mut on_block| {
            let t = std::thread::spawn(move || {
                for chunk in vec![1200i16; 16_000].chunks(1600) {
                    on_block(chunk);
                }
                std::thread::sleep(Duration::from_millis(30));
                on_block(&[]); // unerwartetes EOF des Readers
            });
            let stop: StopCapture = Box::new(move || t.join().map_err(|_| "weg".into()));
            Ok(stop.into())
        }),
        post: Box::new(|raw| raw.to_string()),
        injector: Box::new(Screen::default()),
        notify: Box::new(move |m| h.lock().unwrap().push(m.into())),
        patience: PATIENT,
    })
    .unwrap();
    let stopper = d.stopper();
    let thread = std::thread::spawn(move || d.run());
    eventually("Modell bereit", || request(&socket, "status").unwrap()["model"] == "ready");
    assert_eq!(request(&socket, "start").unwrap()["state"], "recording");
    eventually("EOF als Teilaufnahme gesichert", || {
        RecordingStore::new(dir.path().join("recordings")).pending().iter().any(|p| p.partial && p.text.is_some())
    });
    let p = RecordingStore::new(dir.path().join("recordings")).pending().remove(0);
    assert_eq!((p.partial, p.text.as_deref()), (true, Some("bis EOF")));
    assert!(hints.lock().unwrap().iter().any(|x| x.contains("Mikrofon") && x.contains("ausgefallen")));
    assert_eq!(request(&socket, "stop").unwrap()["error"]["code"], "not_recording");
    stopper.stop();
    thread.join().unwrap().unwrap();
}

#[test]
fn recording_to_processing_is_one_atomic_state_change_and_delivery_time_covers_input() {
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    use tell_core::platform::TextInjector;

    struct SlowScreen(Mutex<Vec<String>>);
    impl TextInjector for SlowScreen {
        fn name(&self) -> &'static str {
            "slow"
        }
        fn insert(&self, text: &str) -> Result<(), InjectError> {
            std::thread::sleep(Duration::from_millis(180));
            self.0.lock().unwrap().push(text.into());
            Ok(())
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("run/tell.sock");
    let capture_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let capture_done_thread = capture_done.clone();
    let d = Daemon::bind(&socket, Services {
        recordings: dir.path().join("recordings"),
        load_engine: Box::new(|| Ok(Arc::new(MockAsr::text("langsam")))), 
        capture: Box::new(move |mut on_block| {
            let done = capture_done_thread.clone();
            let t = std::thread::spawn(move || {
                for _ in 0..10 {
                    on_block(&vec![2000i16; 1600]);
                }
                done.store(true, std::sync::atomic::Ordering::SeqCst);
            });
            let stop: StopCapture = Box::new(move || t.join().map_err(|_| "weg".into()));
            Ok(stop.into())
        }),
        post: Box::new(|raw| raw.to_string()),
        injector: Box::new(SlowScreen(Mutex::default())),
        notify: Box::new(|_| ()),
        patience: PATIENT,
    })
    .unwrap();
    let stopper = d.stopper();
    let thread = std::thread::spawn(move || d.run());
    eventually("Modell bereit", || request(&socket, "status").unwrap()["model"] == "ready");
    let watch_sock = socket.clone();
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let (recording_tx, recording_rx) = std::sync::mpsc::channel();
    let watcher = std::thread::spawn(move || {
        let mut stream = UnixStream::connect(&watch_sock).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        writeln!(stream, "{{\"cmd\":\"watch\"}}").unwrap();
        let mut reader = BufReader::new(stream);
        let mut events = Vec::new();
        let mut line = String::new();
        let mut saw_recording = false;
        while reader.read_line(&mut line).unwrap_or(0) > 0 {
            let v: Value = serde_json::from_str(&line).unwrap();
            if events.is_empty() {
                let _ = ready_tx.send(());
            }
            if !saw_recording && v["state"] == "recording" {
                saw_recording = true;
                let _ = recording_tx.send(());
            }
            let done = saw_recording && v["state"] == "idle";
            events.push(v);
            line.clear();
            if done {
                break;
            }
        }
        events
    });
    ready_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(request(&socket, "start").unwrap()["state"], "recording");
    recording_rx.recv_timeout(Duration::from_secs(10)).expect("watch hat den Aufnahme-Zustand gemeldet");
    eventually("Aufnahme-Blöcke geliefert", || capture_done.load(std::sync::atomic::Ordering::SeqCst));
    let t = std::time::Instant::now();
    let answer = request(&socket, "stop").unwrap();
    let elapsed = t.elapsed().as_millis() as u64;
    assert_eq!(answer["text"], "langsam");
    assert!(answer["text_ms"].as_u64().unwrap() >= 180, "Zustellzeit bis nach der Eingabe: {answer}");
    assert!(elapsed >= 180);
    let events = watcher.join().unwrap();
    let states: Vec<&str> = events.iter().map(|e| e["state"].as_str().unwrap_or("")).collect();
    let rec_at = states.iter().position(|s| *s == "recording").expect("recording");
    let trans_at = states.iter().position(|s| *s == "transcribing").expect("transcribing");
    let idle_after = states[trans_at..].iter().position(|s| *s == "idle").expect("idle");
    assert!(trans_at > rec_at, "{states:?}");
    assert!(!states[rec_at..trans_at].contains(&"idle"), "kein Idle zwischen Recording und Processing: {states:?}");
    assert_eq!(idle_after, 1, "direkt nach dem Einfügen idle: {states:?}");
    stopper.stop();
    thread.join().unwrap().unwrap();
}


/// Zählt die Recognition-Reihenfolge: alte Aufnahmen (Wert 100) und Live (Wert 500).
/// Das erste alte Stück hält an, bis der Test das Live-Diktat eingereiht hat.
struct OrderedAsr {
    order: Mutex<Vec<&'static str>>,
    first_started: Mutex<Option<std::sync::mpsc::Sender<()>>>,
    first_release: Mutex<Option<std::sync::mpsc::Receiver<()>>>,
}

impl AsrEngine for OrderedAsr {
    fn name(&self) -> String {
        "ordered".into()
    }
    fn transcribe(&self, s: &[f32], _: u32) -> Result<String, AsrError> {
        if s.iter().all(|x| *x == 0.0) {
            return Ok(String::new());
        }
        let is_live = s.iter().any(|x| *x > 0.01);
        let tag = if is_live { "live" } else { "alt" };
        if !is_live {
            let started = self.first_started.lock().unwrap_or_else(|p| p.into_inner()).take();
            if let Some(tx) = started {
                let _ = tx.send(());
                let release = self.first_release.lock().unwrap_or_else(|p| p.into_inner()).take();
                if let Some(rx) = release {
                    let _ = rx.recv_timeout(Duration::from_secs(10));
                }
            }
        }
        self.order.lock().unwrap().push(tag);
        Ok(tag.into())
    }
}

#[test]
fn live_dictation_jumps_between_recovery_items_and_is_never_marked_done_by_recovery() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path().join("recordings"));
    let mut old_ids = Vec::new();
    for _ in 0..2 {
        let mut rec = store.start(16_000).unwrap();
        rec.write_block(&vec![100i16; 16_000]).unwrap();
        old_ids.push(rec.finish().unwrap().id);
    }
    let (started_tx, started_rx) = std::sync::mpsc::channel();
    let (release_tx, release_rx) = std::sync::mpsc::channel();
    let asr = Arc::new(OrderedAsr {
        order: Mutex::default(),
        first_started: Mutex::new(Some(started_tx)),
        first_release: Mutex::new(Some(release_rx)),
    });
    let engine = asr.clone();
    let r = run_in(dir, vec![500i16; 16_000], 0, Screen::default(), PATIENT, move || Ok(engine));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    started_rx.recv_timeout(Duration::from_secs(10)).expect("Recovery hat das erste alte Stück begonnen");
    assert_eq!(r.ask("start")["state"], "recording");
    let stop_socket = r.socket.clone();
    let stopping = std::thread::spawn(move || request(&stop_socket, "stop").unwrap());
    // Warten, bis die Zustellung das Live-Diktat abgeschlossen und in die Warteschlange gelegt hat:
    // Zustand wechselt zu transcribing und die fertige Live-WAV (nicht eine der alten) liegt auf der Platte.
    eventually("Live-Diktat beendet und eingereiht", || {
        let live_wav = std::fs::read_dir(r.dir.path().join("recordings"))
            .map(|entries| {
                entries
                    .flatten()
                    .filter(|e| {
                        let name = e.file_name().to_string_lossy().to_string();
                        name.ends_with(".wav") && !name.ends_with(".done.wav") && !old_ids.iter().any(|id| name == format!("{id}.wav"))
                    })
                    .count()
            })
            .unwrap_or(0);
        r.ask("status")["state"] == "transcribing" && live_wav == 1
    });
    // Zwischen fertiger WAV (Ende close_live) und push_live liegen im Dienst nur noch wenige Anweisungen;
    // das kurze Nachfassen gibt dem Annahme-Thread sicher Zeit, den Live-Job in die Prioritätswarteschlange zu legen.
    std::thread::sleep(Duration::from_millis(50));
    release_tx.send(()).unwrap();
    let live = stopping.join().unwrap();
    assert_eq!(live["text"], "live", "{live}");
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["live"]);
    eventually("beide alten Aufnahmen nachgeholt", || r.pending().iter().all(|p| p.1.is_some()));
    let order = asr.order.lock().unwrap().clone();
    assert_eq!(order.iter().filter(|x| **x == "live").count(), 1, "{order:?}");
    let live_pos = order.iter().position(|x| *x == "live").unwrap();
    assert!(live_pos <= 1 && order.len() >= 2, "Live wird zwischen den alten Stücken vorgezogen: {order:?}");
    assert_eq!(order[order.len() - 1], "alt", "nach Live geht das nächste alte Stück weiter: {order:?}");
    // Live wurde normal zugestellt und nicht von Recovery umbenannt/überschrieben
    let pending_ids: Vec<String> = r.pending_ids();
    for id in &old_ids {
        assert!(pending_ids.contains(id), "alte Aufnahme bleibt offen: {id} in {pending_ids:?}");
    }
    assert_eq!(pending_ids.len(), 2);
    assert!(std::fs::read_dir(r.dir.path().join("recordings")).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".done.wav")).count() == 1);
    r.end().unwrap();
}

/// Ein Neustart hört eine nicht verstandene Aufnahme nicht noch einmal, eine unterbrochene schon. Der ausdrückliche Auftrag
/// nimmt auch die nicht verstandene.
#[test]
fn startup_leaves_a_dictation_alone_that_was_not_understood() {
    let dir = tempfile::tempdir().unwrap();
    let store = RecordingStore::new(dir.path().join("recordings"));
    let old: Vec<_> = (0..2)
        .map(|_| {
            let mut rec = store.start(16_000).unwrap();
            rec.write_block(&vec![100i16; 16_000]).unwrap();
            rec.finish().unwrap()
        })
        .collect();
    std::fs::write(old[0].raw_text_path(), "Спасибо за внимание").unwrap();
    let r = run_in(dir, vec![], 0, Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("nachgeholt"))));
    eventually("unterbrochene Aufnahme nachgeholt", || old[1].text_path().exists() && r.ask("status")["recovering"] == 0);
    assert!(!old[0].text_path().exists() && old[0].wav.exists(), "nicht verstanden bleibt liegen");
    let v = request_json(&r.socket, &serde_json::json!({"cmd": "recover"})).unwrap();
    assert_eq!(v["transcribed"], 2, "{v}");
    assert_eq!(std::fs::read_to_string(old[0].text_path()).unwrap(), "nachgeholt");
    r.end().unwrap();
}

#[test]
fn insert_last_inserts_the_latest_saved_text_even_from_a_failed_dictation() {
    let dir = tempfile::tempdir().unwrap();
    let rec_dir = dir.path().join("recordings");
    std::fs::create_dir_all(&rec_dir).unwrap();
    std::fs::write(rec_dir.join("rec-20261201-100000-aaaa.wav"), tell_core::wav::header(0, 16_000, 1)).unwrap();
    std::fs::write(rec_dir.join("rec-20261201-100000-aaaa.txt"), "letzter gesicherter Text").unwrap();
    let r = run_in(dir, vec![], 0, Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("x"))));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    let v = request_json(&r.socket, &serde_json::json!({"cmd": "insert_last"})).unwrap();
    assert_eq!((v["ok"].as_bool(), v["text"].as_str()), (Some(true), Some("letzter gesicherter Text")), "{v}");
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["letzter gesicherter Text"]);
    // Recovery-Annahme über den Daemon ist ehrlich bestätigt
    let q = request_json(&r.socket, &serde_json::json!({"cmd": "recover", "queued": true})).unwrap();
    assert_eq!((q["ok"].as_bool(), q["queued"].as_bool()), (Some(true), Some(true)), "{q}");
    r.end().unwrap();
}

fn escape(r: &Run, id: u64, down: bool) {
    let reply = request_json(&r.socket, &serde_json::json!({"cmd":"escape", "recording_id":id, "down":down})).unwrap();
    assert_eq!(reply["ok"], true);
}

#[test]
fn short_escape_cancels_only_its_own_recording() {
    let r = run(seconds(1), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("Hallo"))));
    let first = r.ask("start")["recording_id"].as_u64().unwrap();
    escape(&r, first, true);
    assert_eq!(r.ask("status")["state"], "idle");
    assert!(r.screen.pasted.lock().unwrap().is_empty());
    assert_eq!(r.ask("start")["state"], "recording");
    escape(&r, first, false);
    escape(&r, first, true);
    let status = r.ask("status");
    assert!(status["cancel_hint_seconds"].is_null());
    assert_eq!(status["state"], "recording");
    assert_eq!(r.ask("stop")["text"], "Hallo");
    assert!(matches!(r.end(), Ok(End::Stopped)));
}

#[test]
#[ignore = "Echtzeitprüfung des Daemon-Protokolls über 33 Sekunden"]
fn armed_escape_keeps_capture_and_normal_delivery_alive() {
    let r = run(seconds(32), Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("Hallo"))));
    let first = r.ask("start")["recording_id"].as_u64().unwrap();
    std::thread::sleep(Duration::from_secs(30));
    escape(&r, first, true);
    let armed = r.ask("status");
    assert_eq!(armed["state"], "recording");
    assert!(armed["cancel_hint_seconds"].as_f64().unwrap() > 0.0);
    escape(&r, first, true);
    std::thread::sleep(Duration::from_millis(2550));
    let expired = r.ask("status");
    assert!(expired["cancel_hint_seconds"].is_null());
    assert!(expired["seconds"].as_f64().unwrap() > armed["seconds"].as_f64().unwrap());
    escape(&r, first, false);
    escape(&r, first, true);
    assert!(r.ask("status")["cancel_hint_seconds"].as_f64().is_some());
    let result = r.ask("stop");
    assert_eq!(result["seconds"], 32.0);
    assert_eq!(result["text"], "Hallo");
    assert_eq!(*r.screen.pasted.lock().unwrap(), ["Hallo"]);
    assert!(r.ask("status")["cancel_hint_seconds"].is_null());
    let second = r.ask("start")["recording_id"].as_u64().unwrap();
    assert!(r.ask("status")["cancel_hint_seconds"].is_null());
    escape(&r, second, true);
    assert_eq!(r.ask("status")["state"], "idle");
    assert!(matches!(r.end(), Ok(End::Stopped)));
}

#[test]
#[ignore = "30 Sekunden Echtzeit, nur ohne DISPLAY oder unter isoliertem Xvfb"]
fn armed_escape_notifies_only_x11() {
    use HotkeyBackend::*;
    let runs = [X11, Hyprland, WaylandPortal, Windows, Unsupported].map(|backend| {
        let runner = Arc::new(ScriptedRunner::new(&["notify-send", "hyprctl"], |_| Ok(CmdOutput::ok("ok"))));
        let screen = Screen { escape_backend: Some((backend.clone(), runner.clone())), ..Default::default() };
        let r = run(seconds(1), screen, PATIENT, || Ok(Arc::new(MockAsr::text("Hallo"))));
        let id = r.ask("start")["recording_id"].as_u64().unwrap();
        (backend, Arc::strong_count(&runner), runner, r, id)
    });
    std::thread::sleep(Duration::from_secs(30));
    for (_, _, runner, r, id) in &runs {
        assert!(!runner.calls().iter().any(|c| c.program == "notify-send"));
        escape(r, *id, true);
        assert!(r.ask("status")["cancel_hint_seconds"].as_f64().unwrap() > 0.0);
    }
    for (backend, before, runner, r, _) in runs {
        eventually("Benachrichtigung beendet", || Arc::strong_count(&runner) == before);
        r.end().unwrap();
        let calls: Vec<_> = runner.calls().into_iter().filter(|c| c.program == "notify-send").collect();
        if backend == X11 {
            assert_eq!(calls.len(), 1);
            assert_eq!(calls[0].args, ["--app-name=Tell", "--expire-time=2500", "Tell", "Nochmal Esc zum Abbrechen"]);
            assert_eq!((calls[0].capture, calls[0].timeout), (false, Duration::from_millis(2500)));
        } else {
            assert!(calls.is_empty(), "{backend:?}: {calls:?}");
        }
    }
}

#[test]
fn escape_rescues_audio_above_three_seconds_even_without_speech() {
    for samples in [48_000, 48_001, 480_000] {
        let r = run(vec![0; samples], Screen::default(), PATIENT, || Ok(Arc::new(MockAsr::text("Hallo"))));
        let id = r.ask("start")["recording_id"].as_u64().unwrap();
        escape(&r, id, true);
        assert_eq!(r.ask("status")["state"], "idle");
        let store = RecordingStore::new(r.dir.path().join("recordings"));
        let pending = store.recover().unwrap();
        assert_eq!(pending.len(), usize::from(samples > 48_000));
        if let Some(p) = pending.first() {
            assert_eq!(store.open(p).unwrap().samples, samples as u64);
            assert!(!p.auto_recover());
        }
        assert!(r.screen.pasted.lock().unwrap().is_empty());
        r.end().unwrap();
    }
}

fn dictate(r: &Run) -> Value {
    r.ask("start");
    r.ask("stop")
}

/// Ein Modell, das jedes Diktat durchzählt: „Text 1“, „Text 2“ …
struct Counting(AtomicUsize);
impl AsrEngine for Counting {
    fn name(&self) -> String {
        "zählt".into()
    }
    fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
        if samples.iter().all(|s| *s == 0.0) {
            return Ok(String::new());
        }
        Ok(format!("Text {}", self.0.fetch_add(1, Ordering::SeqCst) + 1))
    }
}

#[test]
fn rescue_card_names_the_lost_dictation_and_leaks_nothing_into_status() {
    let screen = Screen::default();
    screen.broken.store(true, Ordering::SeqCst);
    let r = run(seconds(1), screen.clone(), PATIENT, || Ok(Arc::new(MockAsr::text("Geheimer Satz"))));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    assert_eq!(r.ask("rescue")["rescue"], Value::Null);
    assert_eq!(dictate(&r)["error"]["code"], "not_pasted");
    let card = r.ask("rescue")["rescue"].clone();
    assert_eq!((card["text"].as_str(), card["cause"].as_str()), (Some("Geheimer Satz"), Some("not_delivered")), "{card}");
    let status = r.ask("status");
    assert!(!status.to_string().contains("Geheimer"), "{status}");
    // Ohne den Namen der Karte wird nichts verworfen
    assert_eq!(r.ask("rescue_dismiss")["error"]["code"], "bad_request");
    assert_eq!(r.ask("rescue")["rescue"], card);
    let v = request_json(&r.socket, &serde_json::json!({"cmd": "rescue_dismiss", "at_ms": card["at_ms"]})).unwrap();
    assert_eq!(v["dismissed"], true);
    assert_eq!(r.ask("rescue")["rescue"], Value::Null);
    assert_eq!(r.pending(), [(SessionState::Transcribed, Some("Geheimer Satz".into()))], "nur die Karte ist weg, nicht der Text");
    r.end().unwrap();
}

#[test]
fn insert_last_runs_once_and_answers_busy_to_a_second_request() {
    let screen = Screen::default();
    screen.broken.store(true, Ordering::SeqCst);
    let r = run(seconds(1), screen.clone(), PATIENT, || Ok(Arc::new(MockAsr::text("einmal"))));
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    dictate(&r);
    screen.broken.store(false, Ordering::SeqCst);
    let before = screen.begun.load(Ordering::SeqCst);
    let closed = screen.gate.lock().unwrap();
    let socket = r.socket.clone();
    let first = std::thread::spawn(move || request(&socket, "insert_last").unwrap());
    eventually("erstes Einfügen läuft", || screen.begun.load(Ordering::SeqCst) > before);
    assert_eq!(r.ask("insert_last")["error"]["code"], "busy");
    drop(closed);
    let first = first.join().unwrap();
    assert_eq!((first["ok"].as_bool(), first["rescued"].as_bool()), (Some(true), Some(true)), "{first}");
    assert_eq!(*screen.pasted.lock().unwrap(), ["einmal"]);
    assert_eq!(r.ask("rescue")["rescue"], Value::Null);
    r.end().unwrap();
}

/// Text des Diktats mit der größten ID auf der Platte
fn newest(r: &Run) -> Option<String> {
    let names = std::fs::read_dir(r.dir.path().join("recordings")).ok()?.flatten().map(|e| e.path());
    let last = names.filter(|p| p.to_string_lossy().ends_with(".txt") && !p.to_string_lossy().ends_with(".raw.txt")).max()?;
    std::fs::read_to_string(last).ok()
}

/// Zustandsmodell der Rettungskarte. Invarianten nach jedem Schritt:
/// R1 die Karte ist genau das jüngste nicht angekommene Diktat, bis es eingefügt oder verworfen wurde,
/// R2 ein gescheitertes Einfügen meldet nie Erfolg und lässt die Karte stehen,
/// R3 Verwerfen mit fremdem Namen ändert nichts,
/// R4 eingefügt wird nur, was das Modell erwartet, genau einmal je Erfolg.
#[test]
fn mbt_rescue_card_survives_until_inserted_or_dismissed() {
    for seed in 1..=4u64 {
        let screen = Screen::default();
        let r = run(seconds(1), screen.clone(), PATIENT, || Ok(Arc::new(Counting(AtomicUsize::new(0)))));
        eventually("Modell bereit", || r.ask("status")["model"] == "ready");
        let (mut n, mut card, mut pasted) = (0, None::<String>, Vec::<String>::new());
        let mut x = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15);
        let mut trace = vec![];
        for _ in 0..24 {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            let broken = x & 16 != 0;
            screen.broken.store(broken, Ordering::SeqCst);
            let step = x % 4;
            trace.push((step, broken));
            match step {
                0 | 1 => {
                    let v = dictate(&r);
                    n += 1;
                    let text = format!("Text {n}");
                    assert_eq!(v["ok"].as_bool(), Some(!broken), "{trace:?}: {v}");
                    if broken { card = Some(text) } else { pasted.push(text) }
                }
                2 => {
                    let v = r.ask("insert_last");
                    // Ohne Karte das jüngste nach ID (Sekundentakt: im Test fallen mehrere Diktate in eine Sekunde)
                    match card.clone().or_else(|| newest(&r)) {
                        None => assert_eq!(v["error"]["code"], "nothing_saved", "{trace:?}"),
                        Some(text) if broken => {
                            assert_eq!((v["error"]["code"].as_str(), v["text"].as_str()), (Some("not_pasted"), Some(text.as_str())), "R2 {trace:?}: {v}");
                        }
                        Some(text) => {
                            assert_eq!((v["ok"].as_bool(), v["text"].as_str(), v["rescued"].as_bool()), (Some(true), Some(text.as_str()), Some(card.is_some())), "{trace:?}: {v}");
                            pasted.push(text);
                            card = None;
                        }
                    }
                }
                _ => {
                    let at = r.ask("rescue")["rescue"]["at_ms"].as_u64();
                    let foreign = request_json(&r.socket, &serde_json::json!({"cmd": "rescue_dismiss", "at_ms": at.unwrap_or(7) + 1})).unwrap();
                    assert_eq!(foreign["dismissed"], false, "R3 {trace:?}");
                    assert_eq!(r.ask("rescue")["rescue"]["text"].as_str(), card.as_deref(), "R3 {trace:?}");
                    if let (Some(at), false) = (at, broken) {
                        let v = request_json(&r.socket, &serde_json::json!({"cmd": "rescue_dismiss", "at_ms": at})).unwrap();
                        assert_eq!(v["dismissed"], true, "{trace:?}");
                        card = None;
                    }
                }
            }
            assert_eq!(r.ask("rescue")["rescue"]["text"].as_str(), card.as_deref(), "R1 {trace:?}");
            assert_eq!(*screen.pasted.lock().unwrap(), pasted, "R4 {trace:?}");
        }
        r.end().unwrap();
    }
}
