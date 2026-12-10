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
use crate::recorder::{DeliverError, Recording, RecordingStore, SafeRecorder, SessionState};
use serde_json::{json, Value};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const RATE: u32 = 16_000;
/// Kürzer ist kein Wort, nur ein versehentlicher Tastendruck
const MIN_SAMPLES: u64 = RATE as u64 / 4;
const MAX_CONNECTIONS: usize = 16;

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
const STUCK_MESSAGE: &str = "Die Erkennung hing, und Tell konnte die Aufnahme nicht zurückstellen (Speicher voll?). Sie ist gesichert (tell recover). Tell hält an, damit es nicht bei jedem Neustart wieder an ihr hängt: Platz schaffen, dann systemctl --user start tell";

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
    started: Instant,
    recorder: Arc<Mutex<Option<SafeRecorder>>>,
    stop: StopCapture,
    /// Samples Vorpuffer am Anfang
    pre_roll: u64,
    early: JoinHandle<Early>,
}

/// Wartet auf das Ergebnis eines eingereihten Diktats
struct Pending {
    result: Receiver<Value>,
    /// meldet, dass der Zustell-Thread jetzt wirklich an diesem Diktat arbeitet (die Zeitgrenze zählt erst ab da)
    begun: Receiver<()>,
    limit: Duration,
}

struct Job {
    recording: Recording,
    early: JoinHandle<Early>,
    released: Instant,
    begun: Sender<()>,
    reply: Sender<Value>,
}

/// Arbeit für den Zustell-Thread, der Reihe nach
enum Work {
    Dictation(Job),
    /// Offene Aufnahmen erkennen, nie einfügen (`only`: nur diese IDs)
    CatchUp { mark_done: bool, only: Option<Vec<String>>, reply: Sender<Value> },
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
    jobs: Sender<Work>,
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
        let (model, error) = match &s.model {
            Model::Loading => ("loading", None),
            Model::Ready(_) => ("ready", None),
            Model::Failed(e) => ("failed", Some(e)),
        };
        let activity = if s.recording_since.is_some() { "recording" } else if s.delivering > 0 { "transcribing" } else { "idle" };
        let hotkey = s.hotkey.as_ref().map(|(ok, detail)| json!({"ok": ok, "detail": detail}));
        json!({"ok": true, "state": activity, "seconds": s.recording_since.map(|t| t.elapsed().as_secs_f64()).unwrap_or(0.0),
               "level": s.level, "model": model, "model_error": error, "pid": std::process::id(), "version": env!("CARGO_PKG_VERSION"),
               "hotkey": hotkey})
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

    fn open_live(self: &Arc<Self>, seq: u64) -> Result<Live, String> {
        let rec = self.store.start(RATE).map_err(|e| format!("Die Aufnahme lässt sich nicht speichern: {e}"))?;
        let recorder = Arc::new(Mutex::new(Some(rec)));
        let (blocks, pending) = channel::<Vec<i16>>();
        let (sink, shared) = (recorder.clone(), self.clone());
        let mut broken = false;
        let on_block: OnBlock = Box::new(move |pcm| {
            if broken {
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
            shared.update(|s| s.level = power.sqrt());
        });
        let started = match (self.capture)(on_block) {
            Ok(s) => s,
            Err(e) => {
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
        Ok(Live { seq, started: Instant::now(), recorder, stop: started.stop, pre_roll: started.pre_roll, early })
    }

    /// Aufnahme beenden und die WAV abschließen. `None`: es war kein Ton drin, der Text enthalten könnte.
    fn close_live(&self, live: Live) -> Result<Option<(Recording, JoinHandle<Early>)>, String> {
        let held = live.started.elapsed();
        let stopped = (live.stop)();
        self.update(|s| (s.recording_since, s.level) = (None, 0.0));
        let recorder = live.recorder.lock().unwrap().take().expect("nur close_live nimmt den Recorder");
        let failure = recorder.failure().map(str::to_string);
        // gesprochen = nach dem Tastendruck; der Vorpuffer allein ist kein Diktat
        let spoken = recorder.samples().saturating_sub(live.pre_roll);
        if let Some(e) = failure {
            if recorder.samples() == 0 {
                recorder.discard();
                return Err(format!("Die Aufnahme lässt sich nicht speichern: {e}"));
            }
            (self.notify)(&format!("Die Aufnahme wurde beendet, weil sie sich nicht weiter speichern ließ ({e}). Bis dahin ist sie gesichert."));
            if spoken < MIN_SAMPLES {
                // Auch kurze Teilaufnahmen nach einem Schreibfehler nie löschen: abschließen oder als `.wav.part` stehen lassen.
                let _ = recorder.finish();
                return Err(format!("Die Aufnahme lässt sich nicht weiter speichern ({e}). Der bisherige Teil ist gesichert: tell recover"));
            }
            let recording = recorder.finish().map_err(|fe| format!("Die Aufnahme ließ sich nicht abschließen ({fe}). Sie ist gesichert: tell recover"))?;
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
            (self.notify)("Das Mikrofon ist während der Aufnahme ausgefallen. Der Text reicht bis dahin.");
        }
        let recording = recorder.finish().map_err(|e| format!("Die Aufnahme ließ sich nicht abschließen ({e}). Sie ist gesichert: tell recover"))?;
        Ok(Some((recording, live.early)))
    }

    /// Aufnahme beenden (mit `only` nur die mit dieser Nummer) und zur Erkennung einreihen. Danach kann sofort die nächste beginnen.
    fn release(&self, only: Option<u64>) -> Result<Pending, Value> {
        let released = Instant::now();
        let mut live = self.live.lock().unwrap();
        let l = live.take_if(|l| only.is_none_or(|seq| l.seq == seq)).ok_or_else(|| fail("not_recording", "Es läuft keine Aufnahme"))?;
        match self.close_live(l) {
            Err(message) => {
                (self.notify)(&message);
                Err(fail("capture_failed", message))
            }
            Ok(None) => Err(json!({"ok": true, "text": ""})),
            Ok(Some((recording, early))) => {
                let (reply, result) = channel();
                let (begun_tx, begun) = channel();
                let limit = self.patience + Duration::from_secs_f64(recording.seconds() * 2.0);
                self.update(|s| s.delivering += 1);
                let _ = self.jobs.send(Work::Dictation(Job { recording, early, released, begun: begun_tx, reply }));
                Ok(Pending { result, begun, limit })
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
        loop {
            match pending.begun.recv_timeout(Duration::from_millis(250)) {
                Err(RecvTimeoutError::Timeout) if !self.state().stopping => {}
                _ => break,
            }
        }
        pending.result.recv_timeout(pending.limit).unwrap_or_else(|_| {
            let message = "Die Erkennung hängt, Tell startet neu. Deine Aufnahme ist gesichert: tell recover";
            (self.notify)(message);
            let mut s = self.state();
            s.hung = true;
            self.shutdown(s);
            fail("hung", message)
        })
    }

    /// Die Taste war Teil einer Kombination (AltGr+Q für „@“): Aufnahme beenden und verwerfen (nur die mit dieser Nummer)
    fn cancel(&self, only: u64) {
        let mut live = self.live.lock().unwrap();
        let Some(l) = live.take_if(|l| l.seq == only) else { return };
        let _ = (l.stop)();
        self.update(|s| (s.recording_since, s.level) = (None, 0.0));
        if let Some(r) = l.recorder.lock().unwrap().take() {
            r.discard();
        }
        drop(live);
        self.restart_if_idle();
    }

    /// Offene Aufnahmen über die geladene Erkennung nachholen (`tell recover --transcribe`, Rückstand beim Start). Jedes Stück
    /// mit Zeitgrenze; hängt eins, kommt die Aufnahme in Quarantäne und der zweite Wert sagt, dass die Engine neu gehört.
    /// Antwort, hing die Erkennung, und ließ sich die Aufnahme dabei nicht zurückstellen
    fn catch_up(&self, mark_done: bool, only: Option<Vec<String>>) -> (Value, bool, bool) {
        let engine = match self.engine() {
            Ok(e) => e,
            Err(e) => return (fail("model_unavailable", e.to_string()), false, false),
        };
        let dog = Watchdog::new(engine, self.patience);
        let items = self.store.catch_up(&Gated::new(&dog, &self.gate), &*self.post, mark_done, only.as_deref());
        let done = items.iter().filter(|i| i.text.is_some()).count();
        if !mark_done && done > 0 {
            (self.notify)(&format!("{done} offene Diktate erkannt, der Text ist gesichert: tell recover"));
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

    /// Nachholen in der Reihe der Diktate (nie gleichzeitig mit einer Erkennung)
    fn queue_catch_up(&self, mark_done: bool, only: Option<Vec<String>>) -> Receiver<Value> {
        let (reply, result) = channel();
        self.update(|s| s.delivering += 1);
        if self.jobs.send(Work::CatchUp { mark_done, only, reply }).is_err() {
            self.update(|s| s.delivering -= 1);
        }
        result
    }

    fn toggle(self: &Arc<Self>) -> Value {
        let recording = self.live.lock().unwrap().is_some();
        if recording { self.finish(self.release(None)) } else { self.start() }
    }

    // MARK: Zustellung

    fn deliver(&self, job: Job) {
        let pasting = Mutex::new(None);
        let injector = Timed { inner: &*self.injector, at: &pasting };
        let _ = job.begun.send(());
        let early = job.early.join().ok();
        // vor dem Loslassen schon erkannte Sekunden (zeigt, dass die Vorab-Erkennung lief)
        let early_seconds = early.as_ref().map(|e| e.samples() as f64 / RATE as f64).unwrap_or(0.0);
        let result = self.engine().map(|engine| {
            // Zeitgrenze je Stück um die innere Engine; das Tor hält die ganze Erkennung (Vorrang vor der Vorab-Erkennung)
            let asr = Continued::new(Arc::new(Watchdog::new(engine, self.patience)), early);
            self.store.deliver(&job.recording, &Gated::new(&asr, &self.gate), &*self.post, &injector)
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
            Ok(Err(DeliverError::Inject { text, .. })) => Some((job.recording.id.clone(), text.clone())),
            _ => None,
        };
        let text_ms = pasting.lock().unwrap().map(|t| t.duration_since(job.released).as_millis() as u64);
        let seconds = job.recording.seconds();
        let mut answer = match result {
            Ok(Ok(d)) => json!({"ok": true, "id": d.id, "text": d.text, "seconds": seconds, "text_ms": text_ms, "early_seconds": early_seconds}),
            Ok(Err(DeliverError::Inject { text, source, .. })) => {
                let message = match source {
                    InjectError::Unsupported(m) => m,
                    other => format!("Einfügen ging nicht ({other}). Dein Text ist gesichert: tell recover"),
                };
                (self.notify)(&message);
                let mut v = fail("not_pasted", message);
                (v["text"], v["seconds"], v["text_ms"]) = (json!(text), json!(seconds), json!(text_ms));
                v
            }
            Ok(Err(DeliverError::NothingRecognized { wav })) => {
                (self.notify)("Nichts erkannt. Die Aufnahme ist gesichert.");
                fail("nothing_recognized", format!("Nichts erkannt. Die Aufnahme liegt unter {}", wav.display()))
            }
            Ok(Err(e)) if hung => {
                let message = if stuck { STUCK_MESSAGE } else { "Die Erkennung hing. Deine Aufnahme ist gesichert (tell recover), Tell startet mit frischer Erkennung neu." };
                (self.notify)(message);
                fail("hung", format!("{message} ({e})"))
            }
            Ok(Err(e)) => self.unrecognized(&job.recording, &e.to_string()),
            Err(e) => self.unrecognized(&job.recording, &e.to_string()),
        };
        if job.recording.partial() {
            answer["partial"] = json!(true);
        }
        let outcome = answer["error"]["code"].as_str().unwrap_or("eingefügt");
        eprintln!("tell: Diktat {} ({seconds:.1} s, davon {early_seconds:.1} s vorab erkannt): {outcome}, Text nach {} ms", job.recording.id, text_ms.unwrap_or(0));
        // `stuck` im selben Schritt wie das Ende der Zustellung: `run` wartet darauf und entscheidet danach über den Neustart
        self.update(|s| {
            s.delivering -= 1;
            s.stuck |= stuck;
        });
        let _ = job.reply.send(answer);
        if let (Some((id, text)), Some(hook)) = (saved, self.on_dictation.get()) {
            hook(&id, &text);
        }
        if hung {
            self.give_up_hung_engine(stuck);
        }
        self.restart_if_idle();
    }

    fn unrecognized(&self, rec: &Recording, detail: &str) -> Value {
        (self.notify)("Das Diktat ist fehlgeschlagen. Deine Aufnahme ist gesichert: tell recover");
        fail("transcribe_failed", format!("{detail}. Aufnahme: {}", rec.wav.display()))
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
        let now = s.restart && live.is_none() && s.delivering == 0;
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
                stream.set_write_timeout(None)?;
                self.queue_catch_up(true, None).recv().unwrap_or_else(|_| fail("stopping", "Tell wird gerade beendet"))
            }
            Some("watch") => return self.watch(&stream),
            _ => fail("bad_request", "Erwartet: {\"cmd\": \"status|start|stop|toggle|restart|recover|watch\"}"),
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

/// Merkt sich, wann der Text fertig war (vor dem Einfügen)
struct Timed<'a> {
    inner: &'a dyn TextInjector,
    at: &'a Mutex<Option<Instant>>,
}

impl TextInjector for Timed<'_> {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        *self.at.lock().unwrap() = Some(Instant::now());
        self.inner.insert(text)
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

        let (jobs, queue) = channel::<Work>();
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
            jobs,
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
                    (s.notify)(&format!("Die Spracherkennung startet nicht: {e}"));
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
        std::thread::spawn(move || {
            for work in queue {
                match work {
                    Work::Dictation(job) => s.deliver(job),
                    Work::CatchUp { mark_done, only, reply } => {
                        let (answer, hung, stuck) = s.catch_up(mark_done, only);
                        s.update(|st| {
                            st.delivering -= 1;
                            st.stuck |= stuck;
                        });
                        let _ = reply.send(answer);
                        if hung {
                            s.give_up_hung_engine(stuck);
                        }
                        s.restart_if_idle();
                    }
                }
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
                    held.remove(&e.trigger);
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
        if let Some(Ok(Some(_))) = open.map(|l| s.close_live(l)) {
            (s.notify)("Tell wurde beendet. Deine Aufnahme ist gesichert: tell recover");
        }
        // auch nach einem Hänger: die Zustellung stellt die Aufnahme noch in Quarantäne (ihre Zeitgrenze läuft mit der des
        // Wartenden ab); endete der Dienst vorher, stieße der Neustart dieselbe Aufnahme wieder an
        let _ = s.changed.wait_timeout_while(s.state(), Duration::from_secs(10), |st| st.delivering > 0);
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
