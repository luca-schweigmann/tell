//! Diktat-Dienst: hält die Spracherkennung warm und nimmt Befehle über einen Unix-Socket an (nur Besitzer, 0600).
//!
//! Protokoll: eine JSON-Zeile hin (`{"cmd": "start"}`), eine zurück. Befehle: `status`, `start`, `stop`, `toggle`,
//! `restart` (nach einem Update: neu starten, sobald kein Diktat mehr läuft), `recover` (offene Aufnahmen erkennen und als
//! erledigt markieren, ohne einzufügen) und `watch` (eine Zeile je Zustandsänderung, für
//! die Pille). Tastendrücke kommen zusätzlich über den Auslöser-Socket
//! (`tell trigger fire`).
//!
//! Jeder Block liegt auf der Platte, bevor irgendetwas anderes mit ihm passiert. Lange Aufnahmen werden schon während des
//! Sprechens erkannt, mit denselben Schnitten in Sprechpausen wie `transcribe_long` danach: gleicher Text, kürzere Wartezeit.
//! Es rechnet immer nur eine Erkennung (`DecodeGate`, Zustellen vor Vorab-Erkennung), jedes Stück mit Zeitgrenze. Hängt eins,
//! bleibt die Aufnahme gesichert (in Quarantäne) und der Dienst endet mit Fehler, damit systemd ihn mit frischer Erkennung
//! neu startet; eine hängende Engine wird nie ein zweites Mal gefragt.

use crate::asr::{AsrEngine, AsrError, Continued, DecodeGate, Early, Gated, SharedEngine, Watchdog};
use crate::platform::linux::OnBlock;
use crate::platform::{HotkeyEvent, InjectError, TextInjector, TriggerId};
use crate::recorder::{CaughtUp, DeliverError, Recording, RecordingStore, SafeRecorder, SessionState};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const RATE: u32 = 16_000;
/// Kürzeste brauchbare Aufnahme: die 100-ms-ONNX-Grenze (1600 Samples bei 16 kHz). Kürzeres ist ein versehentlicher
/// Tastendruck; kurze echte Antworten („Ja“) und Fehlerfragmente ab 100 ms bleiben erhalten.
const MIN_SAMPLES: u64 = crate::asr::MIN_DECODE_SAMPLES as u64;
/// Erst ab dieser Haltedauer und mit Sprache gilt ein mehrdeutiger Modifier-Abbruch (AltGr+Q) als rettungswürdig.
const CANCEL_RESCUE_MIN_HELD: Duration = Duration::from_secs(1);
const SPEECH_RMS_THRESHOLD: f32 = 0.008;
const MAX_CONNECTIONS: usize = 16;
/// Mindestabstand für Pegel-Updates über den `watch`-Socket (~30 Hz statt 50 Hz pro 20-ms-Block)
const LEVEL_UPDATE_INTERVAL: Duration = Duration::from_millis(33);

/// Wird mit (ID, Text) aufgerufen, sobald ein Diktat erkannt und gespeichert ist, nach der Antwort an `dictate` und ohne zu
/// blockieren (Webhooks). Ohne gesetzten Hook kostet es nichts.
pub type DictationHook = Box<dyn Fn(&str, &str) + Send + Sync>;

pub type Engine = Arc<dyn AsrEngine>;
/// Beendet eine laufende Aufnahme; `Err`, wenn das Mikrofon vorher ausgefallen war
pub type StopCapture = Box<dyn FnOnce() -> Result<(), String> + Send>;

/// Eine begonnene Aufnahme. `pre_roll`: so viele Samples Vorpuffer (vor dem Tastendruck) kamen als erster Block; sie zählen
/// nicht zur Mindestlänge, ein kurzes Antippen bleibt ein Antippen.
pub struct Started {
    pub stop: StopCapture,
    pub pre_roll: u64,
}

impl From<StopCapture> for Started {
    fn from(stop: StopCapture) -> Self {
        Self { stop, pre_roll: 0 }
    }
}

/// Alles, was der Dienst von außen braucht (in Tests ersetzt)
pub struct Services {
    pub recordings: PathBuf,
    pub load_engine: Box<dyn FnOnce() -> Result<Engine, AsrError> + Send>,
    pub capture: Box<dyn Fn(OnBlock) -> Result<Started, String> + Send + Sync>,
    pub post: Box<dyn Fn(&str) -> String + Send + Sync>,
    pub injector: Box<dyn TextInjector>,
    /// Hinweis an den Nutzer (Desktop-Benachrichtigung)
    pub notify: Box<dyn Fn(&str) + Send + Sync>,
    /// So lange darf die Erkennung zusätzlich zur doppelten Aufnahmelänge brauchen, bevor sie als hängend gilt
    pub patience: Duration,
}

#[derive(Debug, thiserror::Error)]
pub enum DaemonError {
    #[error("Tell läuft schon ({0})")]
    AlreadyRunning(PathBuf),
    #[error("Socket {0}: {1}")]
    Socket(PathBuf, #[source] io::Error),
    #[error("Die Erkennung hängt, Tell startet neu")]
    Hung,
    /// hing, und die Aufnahme ließ sich nicht zurückstellen: ein Neustart stieße sie wieder an
    #[error("Die Erkennung hing, und die Aufnahme ließ sich nicht zurückstellen (Speicher voll?). Tell startet nicht von selbst neu, sonst hinge es wieder an ihr")]
    Stuck,
}

/// Hinweis, wenn die Erkennung hing und die Aufnahme sich nicht zurückstellen ließ
const STUCK_MESSAGE: &str = "Die Erkennung hing, und Tell konnte die Aufnahme nicht zurückstellen (Speicher voll?). Die Aufnahme ist gesichert. Schaffe etwas Platz und starte den Dienst neu (systemctl --user start tell).";

/// Exit-Code, nach dem systemd den Dienst nicht neu startet (`RestartPreventExitStatus` in `tell.service`)
pub const NO_RESTART_EXIT: i32 = 74;

impl DaemonError {
    pub fn exit_code(&self) -> i32 {
        match self {
            DaemonError::Stuck => NO_RESTART_EXIT,
            _ => 1,
        }
    }
}

// MARK: Zustand

#[derive(Clone, Default)]
enum Model {
    #[default]
    Loading,
    Ready(Engine),
    Failed(String),
}

#[derive(Default)]
struct State {
    model: Model,
    recording_since: Option<Instant>,
    level: f32,
    /// Aufnahmen, deren Text noch nicht eingefügt ist
    delivering: usize,
    /// angestoßene Recovery-Aufnahmen (zählen nicht als „transcribing“ für die Pille)
    recovering: usize,
    /// zählt jede Änderung, damit `watch` nichts doppelt meldet
    version: u64,
    connections: usize,
    stopping: bool,
    hung: bool,
    /// hing an einer Aufnahme, die sich nicht zurückstellen ließ: enden, ohne dass systemd neu startet
    stuck: bool,
    /// ein Update wartet darauf, dass der Dienst umschaltet
    restart: bool,
    /// Eigene Diktat-Taste (X11): belegt oder nicht, mit Erklärung; `None`, wo der Dienst keine Taste selbst greift
    hotkey: Option<(bool, String)>,
}

struct Live {
    /// Eindeutige Nummer dieser Aufnahme (`start` meldet sie zurück): nur wer sie kennt, darf genau diese beenden
    seq: u64,
    /// Aufnahme-ID des Recorders (Basisname, vor einem eventuellen `-teil`)
    rec_id: String,
    started: Instant,
    recorder: Arc<Mutex<Option<SafeRecorder>>>,
    stop: StopCapture,
    /// Samples Vorpuffer am Anfang
    pre_roll: u64,
    /// mindestens ein Block mit sprachlicher Energie (für die AltGr-Rettung)
    speech: Arc<AtomicBool>,
    early: JoinHandle<Early>,
}

/// Wartet auf das Ergebnis eines eingereihten Diktats
struct Pending {
    result: Receiver<Value>,
    /// meldet, dass der Zustell-Thread jetzt wirklich an diesem Diktat arbeitet (die Zeitgrenze zählt erst ab da)
    begun: Receiver<()>,
    /// meldet den Übergang zur Eingabe: ab hier gilt keine Erkennungs-Zeitgrenze mehr, langsames Tippen ist kein Hänger
    pasting: Receiver<()>,
    limit: Duration,
}

struct Job {
    recording: Recording,
    early: JoinHandle<Early>,
    released: Instant,
    /// beim Loslassen erfasstes Zielfenster
    focus: Option<String>,
    begun: Sender<()>,
    paste_started: Sender<()>,
    reply: Sender<Value>,
}

/// Eine Nachhol-Anfrage mit bereits bei der Annahme festgeschriebenen IDs. Je Schritt wird genau eine alte Aufnahme
/// erkannt; danach wird der Rest wieder hinten eingereiht, damit neue Live-Diktate dazwischen vorgezogen werden.
struct RecoveryJob {
    mark_done: bool,
    ids: Vec<String>,
    index: usize,
    results: Vec<crate::recorder::CaughtUp>,
    reply: Sender<Value>,
    dog: Option<Arc<Watchdog>>,
}

enum Work {
    Dictation(Job),
    Recovery(RecoveryJob),
}

#[derive(Default)]
struct QueueState {
    live: std::collections::VecDeque<Job>,
    recovery: std::collections::VecDeque<RecoveryJob>,
}

/// Zweistufige Warteschlange: Live-Diktate haben Vorrang vor dem nächsten alten Recovery-Stück.
struct WorkQueue {
    state: Mutex<QueueState>,
    wake: Condvar,
}

impl WorkQueue {
    fn new() -> Arc<Self> {
        Arc::new(Self { state: Mutex::new(QueueState::default()), wake: Condvar::new() })
    }

    fn push_live(&self, job: Job) {
        self.state.lock().unwrap_or_else(|p| p.into_inner()).live.push_back(job);
        self.wake.notify_one();
    }

    fn push_recovery(&self, job: RecoveryJob) {
        self.state.lock().unwrap_or_else(|p| p.into_inner()).recovery.push_back(job);
        self.wake.notify_one();
    }

    fn pop(&self) -> Work {
        let mut s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        loop {
            if let Some(job) = s.live.pop_front() {
                return Work::Dictation(job);
            }
            if let Some(job) = s.recovery.pop_front() {
                return Work::Recovery(job);
            }
            s = self.wake.wait(s).unwrap_or_else(|p| p.into_inner());
        }
    }
}

struct Shared {
    socket: PathBuf,
    store: RecordingStore,
    capture: Box<dyn Fn(OnBlock) -> Result<Started, String> + Send + Sync>,
    post: Box<dyn Fn(&str) -> String + Send + Sync>,
    injector: Box<dyn TextInjector>,
    notify: Box<dyn Fn(&str) + Send + Sync>,
    patience: Duration,
    state: Mutex<State>,
    changed: Condvar,
    live: Mutex<Option<Live>>,
    /// IDs laufender und eingereihter Live-Diktate: Recovery fasst sie nie an und benennt sie nie vorzeitig um.
    live_ids: Mutex<HashSet<String>>,
    work: Arc<WorkQueue>,
    gate: Arc<DecodeGate>,
    next_recording: AtomicU64,
    on_dictation: OnceLock<DictationHook>,
}

fn fail(code: &str, message: impl Into<String>) -> Value {
    json!({"ok": false, "error": {"code": code, "message": message.into()}})
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    fn update(&self, f: impl FnOnce(&mut State)) {
        let mut s = self.state();
        f(&mut s);
        s.version += 1;
        self.changed.notify_all();
    }

    fn snapshot(s: &State) -> Value {
        let (model, loaded, error) = match &s.model {
            Model::Loading => ("loading", false, None),
            Model::Ready(e) => ("ready", e.model_loaded(), None),
            Model::Failed(e) => ("failed", false, Some(e)),
        };
        let activity = if s.recording_since.is_some() { "recording" } else if s.delivering > 0 { "transcribing" } else { "idle" };
        let hotkey = s.hotkey.as_ref().map(|(ok, detail)| json!({"ok": ok, "detail": detail}));
        json!({"ok": true, "state": activity, "seconds": s.recording_since.map(|t| t.elapsed().as_secs_f64()).unwrap_or(0.0),
               "level": s.level, "model": model, "model_error": error, "pid": std::process::id(), "version": env!("CARGO_PKG_VERSION"),
               "model_loaded": loaded, "hotkey": hotkey})
    }

    /// Wartet, bis das Modell geladen ist
    fn engine(&self) -> Result<Engine, AsrError> {
        let s = self.changed.wait_while(self.state(), |s| matches!(s.model, Model::Loading)).unwrap();
        match &s.model {
            Model::Ready(e) => Ok(e.clone()),
            Model::Failed(m) => Err(AsrError::Unavailable(m.clone())),
            Model::Loading => unreachable!("wait_while wartet das Laden ab"),
        }
    }

    // MARK: Aufnahme

    fn start(self: &Arc<Self>) -> Value {
        let mut live = self.live.lock().unwrap();
        if self.state().stopping {
            let message = "Tell startet gerade neu oder wird beendet. Diktiere gleich noch einmal.";
            (self.notify)(message);
            return fail("stopping", message);
        }
        if live.is_some() {
            return fail("recording", "Die Aufnahme läuft schon");
        }
        let seq = self.next_recording.fetch_add(1, Ordering::Relaxed) + 1;
        match self.open_live(seq) {
            Ok(l) => {
                *live = Some(l);
                self.update(|s| s.recording_since = Some(Instant::now()));
                json!({"ok": true, "state": "recording", "recording_id": seq})
            }
            Err(message) => {
                (self.notify)(&message);
                fail("capture_failed", message)
            }
        }
    }

    fn mark_live_id(&self, id: &str) {
        let mut set = self.live_ids.lock().unwrap_or_else(|p| p.into_inner());
        set.insert(id.to_string());
        if let Some(base) = id.strip_suffix("-teil") {
            set.insert(base.to_string());
        }
    }

    fn unmark_live_id(&self, id: &str) {
        let mut set = self.live_ids.lock().unwrap_or_else(|p| p.into_inner());
        set.remove(id);
        if let Some(base) = id.strip_suffix("-teil") {
            set.remove(base);
        }
    }

    fn is_live_id(&self, id: &str) -> bool {
        let set = self.live_ids.lock().unwrap_or_else(|p| p.into_inner());
        set.contains(id) || id.strip_suffix("-teil").is_some_and(|base| set.contains(base))
    }

    fn open_live(self: &Arc<Self>, seq: u64) -> Result<Live, String> {
        let rec = self.store.start(RATE).map_err(|_| "Die Aufnahme lässt sich nicht speichern. Prüfe den freien Speicherplatz.".to_string())?;
        let rec_id = rec.id().to_string();
        self.mark_live_id(&rec_id);
        let recorder = Arc::new(Mutex::new(Some(rec)));
        let (blocks, pending) = channel::<Vec<i16>>();
        let (sink, shared) = (recorder.clone(), self.clone());
        let speech = Arc::new(AtomicBool::new(false));
        let speech_sink = speech.clone();
        let mut broken = false;
        let mut last_level_push: Option<Instant> = None;
        let mut pending_level = 0.0f32;
        let on_block: OnBlock = Box::new(move |pcm| {
            if broken {
                return;
            }
            if pcm.is_empty() {
                // Unerwartetes Ende des Audio-Readers (EOF/Fehler): sofort als Teilaufnahme markieren, melden und abschließen.
                broken = true;
                if let Some(r) = sink.lock().unwrap().as_mut() {
                    r.mark_partial();
                }
                let shared = shared.clone();
                std::thread::spawn(move || {
                    (shared.notify)("Das Mikrofon ist während der Aufnahme ausgefallen. Der Text reicht bis dahin.");
                    shared.finish(shared.release(Some(seq)));
                });
                return;
            }
            let saved = sink.lock().unwrap().as_mut().map(|r| r.write_block(pcm));
            if let Some(Err(_)) = saved {
                broken = true;
                // eigener Thread: das Beenden wartet auf diesen hier
                let shared = shared.clone();
                std::thread::spawn(move || shared.finish(shared.release(Some(seq))));
                return;
            }
            let _ = blocks.send(pcm.to_vec());
            let power = pcm.iter().map(|s| (*s as f32 / 32_768.0).powi(2)).sum::<f32>() / pcm.len().max(1) as f32;
            let rms = power.sqrt();
            if rms >= SPEECH_RMS_THRESHOLD {
                speech_sink.store(true, Ordering::SeqCst);
            }
            pending_level = pending_level.max(rms);
            let now = Instant::now();
            if last_level_push.is_none_or(|t| now.duration_since(t) >= LEVEL_UPDATE_INTERVAL) {
                last_level_push = Some(now);
                let level = std::mem::take(&mut pending_level);
                shared.update(|s| s.level = level);
            }
        });
        let started = match (self.capture)(on_block) {
            Ok(s) => s,
            Err(e) => {
                self.unmark_live_id(&rec_id);
                if let Some(r) = recorder.lock().unwrap().take() {
                    r.discard();
                }
                return Err(e);
            }
        };
        let shared = self.clone();
        let ready = move || match shared.state().model.clone() {
            Model::Ready(e) => Some(Arc::new(Watchdog::new(e, shared.patience)) as SharedEngine),
            _ => None,
        };
        let gate = self.gate.clone();
        let early = std::thread::spawn(move || Early::run(&ready, pending, RATE, Some(&gate)));
        Ok(Live { seq, rec_id, started: Instant::now(), recorder, stop: started.stop, pre_roll: started.pre_roll, speech, early })
    }

    /// Aufnahme beenden und die WAV abschließen. `None`: es war kein Ton drin, der Text enthalten könnte.
    fn close_live(&self, live: Live) -> Result<Option<(Recording, JoinHandle<Early>)>, String> {
        let held = live.started.elapsed();
        let stopped = (live.stop)();
        let mut recorder = live.recorder.lock().unwrap().take().expect("nur close_live nimmt den Recorder");
        let failure = recorder.failure().map(str::to_string);
        // gesprochen = nach dem Tastendruck; der Vorpuffer allein ist kein Diktat
        let spoken = recorder.samples().saturating_sub(live.pre_roll);
        if failure.is_some() {
            if recorder.samples() == 0 {
                recorder.discard();
                return Err("Die Aufnahme lässt sich nicht speichern. Prüfe den freien Speicherplatz.".into());
            }
            (self.notify)("Die Aufnahme wurde beendet, weil sie sich nicht weiter speichern ließ. Bis dahin ist sie gesichert.");
            if spoken < MIN_SAMPLES {
                // Auch kurze Teilaufnahmen nach einem Schreibfehler nie löschen: abschließen oder als `.wav.part` stehen lassen.
                let _ = recorder.finish();
                return Err("Die Aufnahme lässt sich nicht weiter speichern. Der bisherige Teil ist gesichert und bleibt erhalten.".into());
            }
            let recording = recorder.finish().map_err(|_| "Die Aufnahme ließ sich nicht abschließen. Sie ist gesichert und bleibt erhalten.".to_string())?;
            return Ok(Some((recording, live.early)));
        }
        if spoken < MIN_SAMPLES {
            let silent = spoken == 0 && held > Duration::from_secs(1);
            recorder.discard();
            return match stopped {
                Err(detail) => Err(format!("Das Mikrofon ist ausgefallen. {detail}").trim().to_string()),
                Ok(()) if silent => Err("Das Mikrofon liefert keinen Ton".into()),
                Ok(()) => Ok(None),
            };
        }
        if stopped.is_err() {
            recorder.mark_partial();
            (self.notify)("Das Mikrofon ist während der Aufnahme ausgefallen. Der Text reicht bis dahin.");
        }
        let recording = recorder.finish().map_err(|_| "Die Aufnahme ließ sich nicht abschließen. Sie ist gesichert und bleibt erhalten.".to_string())?;
        Ok(Some((recording, live.early)))
    }

    /// Aufnahme beenden (mit `only` nur die mit dieser Nummer) und zur Erkennung einreihen. Danach kann sofort die nächste beginnen.
    fn release(&self, only: Option<u64>) -> Result<Pending, Value> {
        let released = Instant::now();
        let focus = self.injector.capture_focus();
        let mut live = self.live.lock().unwrap();
        let l = live.take_if(|l| only.is_none_or(|seq| l.seq == seq)).ok_or_else(|| fail("not_recording", "Es läuft keine Aufnahme"))?;
        let base = l.rec_id.clone();
        // Aufnahme -> Verarbeitung in genau einer Zustandsänderung; kein Zwischen-Idle für die Pille.
        self.update(|s| {
            s.recording_since = None;
            s.level = 0.0;
            s.delivering += 1;
        });
        let closed = self.close_live(l);
        match closed {
            Err(message) => {
                self.unmark_live_id(&base);
                self.update(|s| s.delivering -= 1);
                (self.notify)(&message);
                Err(fail("capture_failed", message))
            }
            Ok(None) => {
                self.unmark_live_id(&base);
                self.update(|s| s.delivering -= 1);
                Err(json!({"ok": true, "text": ""}))
            }
            Ok(Some((recording, early))) => {
                // Kein Fenster zwischen Unmarkieren der laufenden und Markieren der eingereihten ID: Recovery darf das
                // fertige Live-Diktat auch nicht in diesem Mikrosekunden-Fenster als „alt“ einordnen.
                self.mark_live_id(&recording.id);
                let (reply, result) = channel();
                let (begun_tx, begun) = channel();
                let (paste_tx, pasting) = channel();
                let limit = self.patience + Duration::from_secs_f64(recording.seconds() * 2.0);
                self.work.push_live(Job { recording, early, released, focus, begun: begun_tx, paste_started: paste_tx, reply });
                Ok(Pending { result, begun, pasting, limit })
            }
        }
    }

    /// Wartet, bis der Text eingefügt ist oder der Fehler feststeht
    fn finish(&self, released: Result<Pending, Value>) -> Value {
        let pending = match released {
            Ok(p) => p,
            Err(answer) => {
                self.restart_if_idle();
                return answer;
            }
        };
        // Die Zeitgrenze zählt ab Beginn der Erkennung dieses Diktats, nicht ab dem Einreihen: hinter einer langen Aufnahme oder
        // einem Nachhol-Stapel wartet ein kurzes Diktat sonst unverschuldet ab und würde als „hängend“ den gesunden Dienst beenden.
        // Hängt die Erkennung davor, beendet deren eigene Zeitgrenze den Dienst (`stopping`), dann gilt unsere sofort.
        // Ab dem Übergang zur Eingabe (paste_started) gilt sie nicht mehr: langsames Tippen ist kein ASR-Hänger.
        let mut begun = false;
        let mut pasting = false;
        let mut deadline: Option<Instant> = None;
        loop {
            if !begun && !matches!(pending.begun.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty)) {
                begun = true;
            }
            if !pasting && pending.pasting.try_recv().is_ok() {
                pasting = true;
            }
            if begun && deadline.is_none() {
                deadline = Some(Instant::now() + pending.limit);
            }
            if let Ok(answer) = pending.result.try_recv() {
                return answer;
            }
            let timed_out = !pasting && deadline.is_some_and(|d| Instant::now() >= d) && !self.state().stopping;
            if timed_out {
                let message = "Die Erkennung hängt, Tell startet neu. Deine Aufnahme ist gesichert.";
                (self.notify)(message);
                let mut s = self.state();
                s.hung = true;
                self.shutdown(s);
                return fail("hung", message);
            }
            match pending.result.recv_timeout(Duration::from_millis(25)) {
                Ok(answer) => return answer,
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => {
                    return fail("stopping", "Tell wurde beendet, bevor das Diktat fertig war. Die Aufnahme ist gesichert.");
                }
            }
        }
    }

    /// Die Taste war Teil einer Kombination (AltGr+Q für „@“): kurze Antippen verwerfen, längere sprachhaltige
    /// Aufnahmen lokal retten und im Verlauf erkennen, ohne automatisch einzufügen.
    fn cancel(&self, only: u64) {
        let mut live = self.live.lock().unwrap();
        let Some(l) = live.take_if(|l| l.seq == only) else { return };
        let base = l.rec_id.clone();
        let held = l.started.elapsed();
        let stopped = (l.stop)();
        self.update(|s| (s.recording_since, s.level) = (None, 0.0));
        let recorder = l.recorder.lock().unwrap().take();
        let speech = l.speech.load(Ordering::SeqCst);
        let pre_roll = l.pre_roll;
        drop(live);
        self.unmark_live_id(&base);
        let Some(rec) = recorder else {
            self.restart_if_idle();
            return;
        };
        let spoken = rec.samples().saturating_sub(pre_roll);
        if held >= CANCEL_RESCUE_MIN_HELD && spoken >= MIN_SAMPLES && speech {
            match rec.finish() {
                Ok(recording) => {
                    if stopped.is_err() {
                        (self.notify)("Das Mikrofon ist während der Aufnahme ausgefallen. Der Text reicht bis dahin.");
                    }
                    (self.notify)("Die Aufnahme nach der Tastenkombination wurde gesichert und wird im Verlauf erkannt (nicht eingefügt).");
                    let _ = self.queue_catch_up(false, Some(vec![recording.id]));
                }
                Err(_) => (self.notify)("Die Aufnahme ließ sich nicht abschließen. Sie bleibt gesichert."),
            }
        } else {
            rec.discard();
        }
        self.restart_if_idle();
    }

    /// Offene Aufnahmen über die geladene Erkennung nachholen (`tell recover --transcribe`, Rückstand beim Start). Jedes Stück
    /// mit Zeitgrenze; hängt eins, kommt die Aufnahme in Quarantäne und der zweite Wert sagt, dass die Engine neu gehört.
    /// Antwort, hing die Erkennung, und ließ sich die Aufnahme dabei nicht zurückstellen
    #[allow(dead_code)]
    fn catch_up(&self, mark_done: bool, only: Option<Vec<String>>) -> (Value, bool, bool) {
        let engine = match self.engine() {
            Ok(e) => e,
            Err(e) => return (fail("model_unavailable", e.to_string()), false, false),
        };
        let dog = Watchdog::new(engine, self.patience);
        let items = self.store.catch_up(&Gated::new(&dog, &self.gate), &*self.post, mark_done, only.as_deref());
        let done = items.iter().filter(|i| i.text.is_some()).count();
        if !mark_done && done > 0 {
            (self.notify)(&format!("{done} offene Diktate erkannt. Der Text ist gesichert und im Verlauf kopierbar."));
        }
        let stuck = items.iter().any(|i| i.stuck);
        if stuck {
            (self.notify)(STUCK_MESSAGE);
        } else if dog.hung() {
            (self.notify)("Die Erkennung hing an einer offenen Aufnahme. Sie bleibt gesichert und wird nicht mehr von selbst wiederholt; Tell startet mit frischer Erkennung neu.");
        }
        (json!({"ok": true, "count": items.len(), "transcribed": done, "sessions": items}), dog.hung() || stuck, stuck)
    }

    /// Die Engine hängt: nach der Antwort enden, damit systemd mit frischer Erkennung neu startet. Mit `stuck` (die Aufnahme
    /// ließ sich nicht zurückstellen) endet der Dienst so, dass systemd ihn nicht neu startet: sonst hinge er sofort wieder.
    fn give_up_hung_engine(&self, stuck: bool) {
        if stuck {
            eprintln!("tell: Erkennung hängt und die Aufnahme ließ sich nicht zurückstellen, Dienst hält an (kein automatischer Neustart)");
        } else {
            eprintln!("tell: Erkennung hängt, Dienst startet neu (offene Aufnahmen sind gesichert)");
        }
        let mut s = self.state();
        s.hung = true;
        s.stuck |= stuck;
        self.shutdown(s);
    }

    /// IDs für eine Recovery-Anfrage genau jetzt festlegen: laufende und eingereihte Live-Diktate sind strikt ausgeschlossen,
    /// älteste zuerst, Quarantäne zuletzt.
    fn recovery_ids(&self, only: Option<Vec<String>>) -> Vec<String> {
        let pending = self.store.pending();
        let mut items: Vec<(bool, String)> = pending
            .iter()
            .filter(|p| !self.is_live_id(&p.id) && only.as_ref().is_none_or(|ids| ids.contains(&p.id)))
            .map(|p| (p.quarantined, p.id.clone()))
            .collect();
        items.reverse();
        items.sort_by_key(|(quarantined, _)| *quarantined);
        items.into_iter().map(|(_, id)| id).collect()
    }

    /// Nachholen annehmen. Liefert `None`, wenn der Dienst gerade beendet wird.
    fn queue_catch_up(&self, mark_done: bool, only: Option<Vec<String>>) -> Option<Receiver<Value>> {
        if self.state().stopping {
            return None;
        }
        let ids = self.recovery_ids(only);
        let (reply, result) = channel();
        self.update(|s| s.recovering += 1);
        self.work.push_recovery(RecoveryJob { mark_done, ids, index: 0, results: Vec::new(), reply, dog: None });
        Some(result)
    }

    /// Ein altes Diktat abarbeiten und den Rest wieder hinten einreihen: dazwischen kommen neue Live-Diktate dran.
    fn recovery_step(&self, mut job: RecoveryJob) {
        if job.ids.is_empty() {
            self.update(|st| st.recovering -= 1);
            let _ = job.reply.send(json!({"ok": true, "count": 0, "transcribed": 0, "sessions": []}));
            self.restart_if_idle();
            return;
        }
        if job.dog.is_none() {
            match self.engine() {
                Ok(engine) => job.dog = Some(Arc::new(Watchdog::new(engine, self.patience))),
                Err(e) => {
                    self.update(|st| st.recovering -= 1);
                    let _ = job.reply.send(fail("model_unavailable", e.to_string()));
                    self.restart_if_idle();
                    return;
                }
            }
        }
        let dog = job.dog.as_ref().expect("gerade gesetzt").clone();
        let id = job.ids[job.index].clone();
        let result = match self.store.pending().into_iter().find(|p| p.id == id) {
            Some(p) => self.store.open(&p).map_err(DeliverError::Io).and_then(|rec| {
                let gated = Gated::new(&*dog, &self.gate);
                let text = self.store.transcribe_only(&rec, &gated, &*self.post)?;
                if job.mark_done {
                    self.store.mark_done(&rec)?;
                }
                Ok(text)
            }),
            None => Err(DeliverError::Io(io::Error::new(io::ErrorKind::NotFound, format!("Aufnahme {id} ist nicht mehr offen")))),
        };
        let hung = result.as_ref().is_err_and(DeliverError::hung);
        job.results.push(match result {
            Ok(text) => CaughtUp { id: id.clone(), text: Some(text), error: None, stuck: false },
            Err(e) => CaughtUp { id: id.clone(), text: None, stuck: matches!(e, DeliverError::Stuck { .. }), error: Some(e.to_string()) },
        });
        job.index += 1;
        if !hung && job.index < job.ids.len() {
            self.work.push_recovery(job);
            return;
        }
        let items = job.results;
        let done = items.iter().filter(|i| i.text.is_some()).count();
        if !job.mark_done && done > 0 {
            (self.notify)(&format!("{done} offene Diktate erkannt. Der Text ist gesichert und im Verlauf kopierbar."));
        }
        let stuck = items.iter().any(|i| i.stuck);
        if stuck {
            (self.notify)(STUCK_MESSAGE);
        } else if dog.hung() {
            (self.notify)("Die Erkennung hing an einer offenen Aufnahme. Sie bleibt gesichert und wird nicht mehr von selbst wiederholt; Tell startet mit frischer Erkennung neu.");
        }
        let answer = json!({"ok": true, "count": items.len(), "transcribed": done, "sessions": items});
        self.update(|st| {
            st.recovering -= 1;
            st.stuck |= stuck;
        });
        let _ = job.reply.send(answer);
        if dog.hung() || stuck {
            self.give_up_hung_engine(stuck);
        }
        self.restart_if_idle();
    }

    fn toggle(self: &Arc<Self>) -> Value {
        let recording = self.live.lock().unwrap().is_some();
        if recording { self.finish(self.release(None)) } else { self.start() }
    }

    /// „Letztes Diktat hier einfügen“: den zuletzt gespeicherten Text (auch gescheitert/teilweise) bewusst an der
    /// Cursor-Position einfügen.
    fn insert_last(&self) -> Value {
        let Some((id, _raw, text)) = self.store.dictation_text(None) else {
            return fail("nothing_saved", "Kein gespeichertes Diktat vorhanden");
        };
        let focus = self.injector.capture_focus();
        match self.injector.insert_at(&text, focus.as_deref()) {
            Ok(()) => {
                if let Some(p) = self.store.pending().into_iter().find(|p| p.id == id) {
                    if let Ok(rec) = self.store.open(&p) {
                        let _ = self.store.mark_done(&rec);
                    }
                }
                json!({"ok": true, "id": id, "text": text})
            }
            Err(e) => {
                let message = match &e {
                    InjectError::Unsupported(m) => m.clone(),
                    _ => "Einfügen ging nicht. Dein Text ist gesichert und im Verlauf kopierbar.".to_string(),
                };
                (self.notify)(&message);
                let mut v = fail("not_pasted", message);
                (v["id"], v["text"]) = (json!(id), json!(text));
                v
            }
        }
    }

    // MARK: Zustellung

    fn deliver(&self, job: Job) {
        let Job { recording, early, released, focus, begun, paste_started, reply } = job;
        let pasting = Mutex::new(None);
        let paste_tx = Mutex::new(Some(paste_started));
        let focused = FocusInjector { inner: &*self.injector, focus: focus.as_deref() };
        // Teilaufnahmen nie blind ins fokussierte Fenster tippen: Text sichern und im Verlauf anbieten (wie Windows).
        let store_only = StoreOnlyInjector { inner: &focused };
        let chosen: &dyn TextInjector = if recording.partial() { &store_only } else { &focused };
        let injector = Timed { inner: chosen, at: &pasting, paste_started: &paste_tx };
        let _ = begun.send(());
        let early = early.join().ok();
        // vor dem Loslassen schon erkannte Sekunden (zeigt, dass die Vorab-Erkennung lief)
        let early_seconds = early.as_ref().map(|e| e.samples() as f64 / RATE as f64).unwrap_or(0.0);
        let result = self.engine().map(|engine| {
            // Zeitgrenze je Stück um die innere Engine; das Tor hält die ganze Erkennung (Vorrang vor der Vorab-Erkennung)
            let asr = Continued::new(Arc::new(Watchdog::new(engine, self.patience)), early);
            self.store.deliver(&recording, &Gated::new(&asr, &self.gate), &*self.post, &injector)
        });
        let (hung, stuck) = match &result {
            Ok(Err(e)) => (e.hung(), matches!(e, DeliverError::Stuck { .. })),
            _ => (false, false),
        };
        if let Some(w) = self.injector.take_warning() {
            eprintln!("tell: {w}");
            (self.notify)(&w);
        }
        // Text gespeichert (eingefügt oder nur im Verlauf): Ereignis für Webhooks
        let saved = match &result {
            Ok(Ok(d)) => Some((d.id.clone(), d.text.clone())),
            Ok(Err(DeliverError::Inject { text, .. })) => Some((recording.id.clone(), text.clone())),
            _ => None,
        };
        // Zustellzeit bis NACH der Eingabe (nicht bis zum Erkennungsende)
        let text_ms = pasting.lock().unwrap().map(|t| t.duration_since(released).as_millis() as u64);
        let seconds = recording.seconds();
        let mut answer = match result {
            Ok(Ok(d)) => json!({"ok": true, "id": d.id, "text": d.text, "seconds": seconds, "text_ms": text_ms, "early_seconds": early_seconds}),
            Ok(Err(DeliverError::Inject { text, source, .. })) => {
                let message = match source {
                    InjectError::Unsupported(m) => m,
                    _ => "Einfügen ging nicht. Dein Text ist gesichert und im Verlauf kopierbar.".into(),
                };
                (self.notify)(&message);
                let mut v = fail("not_pasted", message);
                (v["text"], v["seconds"], v["text_ms"], v["early_seconds"]) = (json!(text), json!(seconds), json!(text_ms), json!(early_seconds));
                v
            }
            Ok(Err(DeliverError::NothingRecognized { .. })) => {
                (self.notify)("Nichts erkannt. Die Aufnahme ist gesichert.");
                fail("nothing_recognized", "Nichts erkannt. Die Aufnahme ist gesichert.")
            }
            Ok(Err(_)) if hung => {
                let message = if stuck { STUCK_MESSAGE } else { "Die Erkennung hing. Deine Aufnahme ist gesichert, Tell startet mit frischer Erkennung neu." };
                (self.notify)(message);
                fail("hung", message)
            }
            Ok(Err(e)) => self.unrecognized(&recording, &e.to_string()),
            Err(e) => self.unrecognized(&recording, &e.to_string()),
        };
        if recording.partial() {
            answer["partial"] = json!(true);
        }
        let outcome = answer["error"]["code"].as_str().unwrap_or("eingefügt");
        let timing = text_ms.map(|ms| format!("Text nach {ms} ms")).unwrap_or_else(|| "Textzeit nicht gemessen".into());
        eprintln!("tell: Diktat {} ({seconds:.1} s, davon {early_seconds:.1} s vorab erkannt): {outcome}, {timing}", recording.id);
        self.unmark_live_id(&recording.id);
        // `stuck` im selben Schritt wie das Ende der Zustellung: `run` wartet darauf und entscheidet danach über den Neustart
        self.update(|s| {
            s.delivering -= 1;
            s.stuck |= stuck;
        });
        let _ = reply.send(answer);
        if let (Some((id, text)), Some(hook)) = (saved, self.on_dictation.get()) {
            hook(&id, &text);
        }
        if hung {
            self.give_up_hung_engine(stuck);
        }
        self.restart_if_idle();
    }

    fn unrecognized(&self, _rec: &Recording, _detail: &str) -> Value {
        (self.notify)("Das Diktat ist fehlgeschlagen. Deine Aufnahme ist gesichert.");
        fail("transcribe_failed", "Das Diktat ist fehlgeschlagen. Die Aufnahme ist gesichert.")
    }

    // MARK: Socket

    fn shutdown(&self, mut s: MutexGuard<'_, State>) {
        if !std::mem::replace(&mut s.stopping, true) {
            drop(s);
            self.changed.notify_all();
            let _ = UnixStream::connect(&self.socket); // weckt accept()
        }
    }

    fn restart(&self) -> Value {
        let mut s = self.state();
        if s.stopping {
            return fail("stopping", "Tell wird gerade beendet");
        }
        s.restart = true;
        drop(s);
        json!({"ok": true, "restarting": self.restart_if_idle()})
    }

    /// Schaltet nach einem Update um, wenn nichts mehr läuft. Entscheidet unter demselben Lock, unter dem Aufnahmen beginnen und
    /// enden: davor begonnene Diktate kommen noch an, danach lehnt `start` ab.
    fn restart_if_idle(&self) -> bool {
        let live = self.live.lock().unwrap();
        let s = self.state();
        let now = s.restart && live.is_none() && s.delivering == 0 && s.recovering == 0;
        if now {
            self.shutdown(s);
        }
        now
    }

    fn serve(self: &Arc<Self>, stream: UnixStream) -> io::Result<()> {
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        stream.set_write_timeout(Some(Duration::from_secs(1)))?;
        let mut line = String::new();
        BufReader::new((&stream).take(4096)).read_line(&mut line)?;
        if line.is_empty() {
            return Ok(()); // nur geprüft, ob der Dienst läuft
        }
        let request: Value = serde_json::from_str(&line).unwrap_or_default();
        let answer = match request["cmd"].as_str() {
            Some("status") => Self::snapshot(&self.state()),
            Some("start") => self.start(),
            Some("stop") => self.finish(self.release(None)),
            Some("toggle") => self.toggle(),
            Some("restart") => self.restart(),
            Some("recover") => {
                if request["queued"].as_bool() == Some(true) {
                    match self.queue_catch_up(true, None) {
                        Some(_) => json!({"ok": true, "queued": true, "pending": self.store.pending().len()}),
                        None => fail("stopping", "Tell wird gerade beendet"),
                    }
                } else {
                    stream.set_write_timeout(None)?;
                    match self.queue_catch_up(true, None) {
                        Some(rx) => rx.recv().unwrap_or_else(|_| fail("stopping", "Tell wird gerade beendet")),
                        None => fail("stopping", "Tell wird gerade beendet"),
                    }
                }
            }
            Some("insert_last") => self.insert_last(),
            Some("watch") => return self.watch(&stream),
            _ => fail("bad_request", "Erwartet: {\"cmd\": \"status|start|stop|toggle|restart|recover|insert_last|watch\"}"),
        };
        writeln!(&stream, "{answer}")
    }

    fn watch(&self, mut stream: &UnixStream) -> io::Result<()> {
        let mut seen = None;
        loop {
            let line = {
                let s = self
                    .changed
                    .wait_while(self.state(), |s| seen == Some(s.version) && !s.stopping)
                    .unwrap();
                if s.stopping {
                    return Ok(());
                }
                seen = Some(s.version);
                Self::snapshot(&s)
            };
            writeln!(stream, "{line}")?;
        }
    }
}

/// Eine gezählte Verbindung, bis sie beantwortet ist
struct Connection(Arc<Shared>);

impl Connection {
    fn open(shared: &Arc<Shared>) -> Option<Self> {
        let mut s = shared.state();
        (s.connections < MAX_CONNECTIONS).then(|| {
            s.connections += 1;
            Self(shared.clone())
        })
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.0.state().connections -= 1;
        self.0.changed.notify_all();
    }
}

/// Prüft vor der Eingabe gegen das beim Loslassen erfasste Zielfenster.
struct FocusInjector<'a> {
    inner: &'a dyn TextInjector,
    focus: Option<&'a str>,
}

impl TextInjector for FocusInjector<'_> {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        self.inner.insert_at(text, self.focus)
    }
    fn take_warning(&self) -> Option<String> {
        self.inner.take_warning()
    }
}

/// Teilaufnahmen werden nur gespeichert, nie automatisch eingefügt.
struct StoreOnlyInjector<'a> {
    inner: &'a dyn TextInjector,
}

impl TextInjector for StoreOnlyInjector<'_> {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn insert(&self, _text: &str) -> Result<(), InjectError> {
        Err(InjectError::Unsupported(
            "Die Aufnahme ist unvollständig. Dein Text wurde gesichert und ist im Verlauf kopierbar.".into(),
        ))
    }
}

/// Meldet den Übergang zur Eingabe (beendet die ASR-Zeitgrenze) und merkt sich das Ende der Eingabe für die Zustellzeit.
struct Timed<'a> {
    inner: &'a dyn TextInjector,
    at: &'a Mutex<Option<Instant>>,
    paste_started: &'a Mutex<Option<Sender<()>>>,
}

impl TextInjector for Timed<'_> {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        if let Some(tx) = self.paste_started.lock().unwrap().take() {
            let _ = tx.send(());
        }
        let result = self.inner.insert(text);
        // auch bei einem Fehler nach begonnenem Einfügen ist der Zeitpunkt gemessen (nie als 0 ms ausgeben)
        *self.at.lock().unwrap() = Some(Instant::now());
        result
    }
}

// MARK: Dienst

pub struct Daemon {
    shared: Arc<Shared>,
    listener: UnixListener,
}

/// Wie der Dienst geendet hat
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    Stopped,
    /// nach einem Update: jetzt soll die neue Version übernehmen
    Restart,
}

/// Beendet den Dienst von außen (Signal, Test)
#[derive(Clone)]
pub struct Stopper(Arc<Shared>);

impl Stopper {
    pub fn stop(&self) {
        let mut s = self.0.state();
        s.restart = false;
        self.0.shutdown(s);
    }
}

/// Trägt den echten Zustand der Diktat-Taste ein (auch später, wenn der Tastengriff endet)
#[derive(Clone)]
pub struct HotkeyReporter(Arc<Shared>);

impl HotkeyReporter {
    pub fn report(&self, ok: bool, detail: impl Into<String>) {
        let detail = detail.into();
        self.0.update(|s| s.hotkey = Some((ok, detail)));
    }
}

/// `$XDG_RUNTIME_DIR/tell/tell.sock`, neben dem Auslöser-Socket
pub fn socket_path(runtime_dir: Option<&str>, home: &Path) -> PathBuf {
    crate::platform::trigger_socket::socket_path(runtime_dir, home).with_file_name("tell.sock")
}

impl Daemon {
    pub fn bind(socket: &Path, services: Services) -> Result<Self, DaemonError> {
        let err = |e| DaemonError::Socket(socket.to_path_buf(), e);
        if let Some(dir) = socket.parent() {
            crate::fsutil::ensure_private_dir(dir).map_err(err)?;
        }
        if UnixStream::connect(socket).is_ok() {
            return Err(DaemonError::AlreadyRunning(socket.to_path_buf()));
        }
        let _ = std::fs::remove_file(socket); // Rest eines abgestürzten Dienstes
        let listener = UnixListener::bind(socket).map_err(err)?;
        crate::fsutil::set_mode(socket, 0o600);

        let work = WorkQueue::new();
        // Rückstand von vor dem Start (Absturz, fehlendes Modell): nach dem Laden erkennen, nie einfügen
        // Aufnahmen in Quarantäne (die Erkennung hing an ihnen) nie automatisch: jeder Neustart hinge sonst wieder
        let backlog: Vec<String> = RecordingStore::new(services.recordings.clone())
            .recover()
            .unwrap_or_default()
            .into_iter()
            .filter(|p| p.state == SessionState::Recorded && !p.quarantined)
            .map(|p| p.id)
            .collect();
        let shared = Arc::new(Shared {
            socket: socket.to_path_buf(),
            store: RecordingStore::new(services.recordings),
            capture: services.capture,
            post: services.post,
            injector: services.injector,
            notify: services.notify,
            patience: services.patience,
            state: Mutex::default(),
            changed: Condvar::new(),
            live: Mutex::new(None),
            live_ids: Mutex::default(),
            work,
            gate: Arc::default(),
            next_recording: AtomicU64::new(0),
            on_dictation: OnceLock::new(),
        });

        let s = shared.clone();
        let load = services.load_engine;
        std::thread::spawn(move || {
            // der erste Durchgang baut Puffer auf und ist sonst langsamer
            let model = match load().and_then(|e| e.transcribe(&vec![0.0; RATE as usize], RATE).map(|_| e)) {
                Ok(e) => Model::Ready(e),
                Err(e) => {
                    (s.notify)("Die Spracherkennung konnte nicht geladen werden. Aufnahmen bleiben gesichert.");
                    Model::Failed(e.to_string())
                }
            };
            let ready = matches!(model, Model::Ready(_));
            s.update(|st| st.model = model);
            if ready && !backlog.is_empty() {
                drop(s.queue_catch_up(false, Some(backlog)));
            }
        });
        let s = shared.clone();
        let queue = shared.work.clone();
        std::thread::spawn(move || loop {
            match queue.pop() {
                Work::Dictation(job) => s.deliver(job),
                Work::Recovery(job) => s.recovery_step(job),
            }
        });
        Ok(Self { shared, listener })
    }

    /// Meldet jedes erkannte und gespeicherte Diktat (ID, Text), etwa an die Webhooks. Einmal setzen, vor `run`.
    pub fn set_dictation_hook(&self, hook: DictationHook) {
        let _ = self.shared.on_dictation.set(hook);
    }

    pub fn stopper(&self) -> Stopper {
        Stopper(self.shared.clone())
    }

    /// Meldet, ob die eigene Diktat-Taste belegt ist (X11), für `status` und `tell doctor`
    pub fn hotkey_reporter(&self) -> HotkeyReporter {
        HotkeyReporter(self.shared.clone())
    }

    /// Halten zum Sprechen: Drücken startet, Loslassen fügt ein
    pub fn follow(&self, events: Receiver<HotkeyEvent>) {
        let s = self.shared.clone();
        std::thread::spawn(move || {
            // Welche Aufnahme gehört zu welcher gehaltenen Taste? Eine abgelehnte Taste (es läuft schon eine Aufnahme) hat
            // keine und darf beim Loslassen oder Abbrechen nie eine fremde Aufnahme beenden oder verwerfen.
            let mut held: HashMap<TriggerId, u64> = HashMap::new();
            for e in events.into_iter().filter(|e| e.trigger != TriggerId::Appshot) {
                if e.pressed {
                    // Wiederholtes Press derselben aktiven Bindung ignorieren: sonst ginge die Zuordnung zum Loslassen verloren
                    // und das Mikrofon bliebe offen.
                    if held.contains_key(&e.trigger) {
                        continue;
                    }
                    if let Some(id) = s.start()["recording_id"].as_u64() {
                        held.insert(e.trigger, id);
                    }
                } else if let Some(id) = held.remove(&e.trigger) {
                    if e.cancelled {
                        s.cancel(id);
                    } else {
                        let (s, released) = (s.clone(), s.release(Some(id)));
                        std::thread::spawn(move || s.finish(released));
                    }
                }
            }
        });
    }

    /// Läuft bis `Stopper::stop` oder bis zum Umschalten nach einem Update. Eine offene Aufnahme wird dann noch gesichert, ein fast fertiges Diktat noch eingefügt.
    pub fn run(self) -> Result<End, DaemonError> {
        let s = &self.shared;
        for stream in self.listener.incoming() {
            if s.state().stopping {
                break;
            }
            let Ok(stream) = stream else { continue };
            match Connection::open(s) {
                Some(c) => {
                    std::thread::spawn(move || c.0.serve(stream));
                }
                None => {
                    let _ = stream.set_write_timeout(Some(Duration::from_millis(100)));
                    let _ = writeln!(&stream, "{}", fail("busy", "Zu viele Verbindungen zu Tell"));
                }
            }
        }
        let _ = std::fs::remove_file(&s.socket);
        let open = s.live.lock().unwrap().take();
        if open.is_some() {
            s.update(|st| (st.recording_since, st.level) = (None, 0.0));
        }
        if let Some(Ok(Some(_))) = open.map(|l| s.close_live(l)) {
            (s.notify)("Tell wurde beendet. Deine Aufnahme ist gesichert.");
        }
        // auch nach einem Hänger: die Zustellung stellt die Aufnahme noch in Quarantäne (ihre Zeitgrenze läuft mit der des
        // Wartenden ab); endete der Dienst vorher, stieße der Neustart dieselbe Aufnahme wieder an
        let _ = s.changed.wait_timeout_while(s.state(), Duration::from_secs(10), |st| st.delivering > 0 || st.recovering > 0);
        // fertige Antworten noch abschicken
        let (st, _) = s.changed.wait_timeout_while(s.state(), Duration::from_secs(1), |st| st.connections > 0).unwrap();
        match &*st {
            State { stuck: true, .. } => Err(DaemonError::Stuck),
            State { hung: true, .. } => Err(DaemonError::Hung),
            State { restart: true, .. } => Ok(End::Restart),
            _ => Ok(End::Stopped),
        }
    }
}

/// Einen Befehl an den laufenden Dienst schicken
pub fn request(socket: &Path, cmd: &str) -> io::Result<Value> {
    request_json(socket, &json!({"cmd": cmd}))
}

/// Wie `request`, mit beliebigem Befehl als JSON
pub fn request_json(socket: &Path, body: &Value) -> io::Result<Value> {
    let stream = UnixStream::connect(socket)?;
    let _ = writeln!(&stream, "{body}"); // bei zu vielen Verbindungen kommt die Antwort schon vorher
    let mut line = String::new();
    BufReader::new(&stream).read_line(&mut line)?;
    serde_json::from_str(&line).map_err(|_| io::Error::other("Tell hat die Verbindung ohne Antwort beendet"))
}
