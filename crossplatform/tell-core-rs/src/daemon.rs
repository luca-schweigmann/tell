//! Diktat-Dienst: hält die Spracherkennung warm und nimmt Befehle über einen Unix-Socket an (nur Besitzer, 0600).
//!
//! Protokoll: eine JSON-Zeile hin (`{"cmd": "start"}`), eine zurück. Befehle: `status`, `start`, `stop`, `toggle`,
//! `restart` (nach einem Update: neu starten, sobald kein Diktat mehr läuft), `recover` (offene Aufnahmen erkennen und als
//! erledigt markieren, ohne einzufügen), `insert_last` (das gerettete, sonst das jüngste Diktat am Cursor einfügen; mit `at_ms`
//! nur genau diese Karte), `rescue` (das Diktat, das nicht ankam: `{"id", "text", "cause", "at_ms"}` oder null),
//! `rescue_dismiss` (`at_ms` nennt die Karte) und `watch` (eine Zeile je Zustandsänderung, für die Pille). Tastendrücke kommen zusätzlich über den
//! Auslöser-Socket (`tell trigger fire`).
//!
//! Jeder Block liegt auf der Platte, bevor irgendetwas anderes mit ihm passiert. Lange Aufnahmen werden schon während des
//! Sprechens erkannt, mit denselben Schnitten in Sprechpausen wie `transcribe_long` danach: gleicher Text, kürzere Wartezeit.
//! Es rechnet immer nur eine Erkennung (`DecodeGate`, Zustellen vor Vorab-Erkennung), jedes Stück mit Zeitgrenze. Hängt eins,
//! bleibt die Aufnahme gesichert (in Quarantäne) und der Dienst endet mit Fehler, damit systemd ihn mit frischer Erkennung
//! neu startet; eine hängende Engine wird nie ein zweites Mal gefragt.
//!
//! Was mit einem Diktat passieren darf (`Policy`), steht vor dem ersten Ton fest. Im Inkognito-Modus gibt es keine Aufnahme auf
//! der Platte: Ton und Text bleiben im Arbeitsspeicher. Jede Aufnahme endet spätestens nach `MAX_RECORDING`.

use crate::activation::{self, ActivationEngine, ActivationMode, CancelKind, Input};
use crate::asr::{AsrEngine, AsrError, AsrOutcome, AsrStatus, Continued, DecodeGate, Early, Gated, SharedEngine, Watchdog};
use crate::config::{profiles, Config};
use crate::escape::{Action, Escape, EscapeGuard};
use crate::history::{self, Access};
use crate::platform::hotkey::CancelReason;
use crate::platform::linux::{EscapeBinding, OnBlock};
use crate::platform::{CommandRunner, HotkeyBackend, HotkeyEvent, InjectError, RunOptions, TextInjector, TriggerId};
use crate::recorder::{CaughtUp, DeliverError, RecorderError, Recording, RecordingStore, SafeRecorder};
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

/// Längste Aufnahme. Danach endet sie von selbst: ein verlorenes Loslassen lässt das Mikrofon nie offen.
pub const MAX_RECORDING: Duration = Duration::from_secs(20 * 60);
/// So oft fragt der Dienst bei gehaltener Taste, ob der Bildschirm gesperrt ist (dann kommt ihr Loslassen nicht mehr an)
const LOCK_POLL: Duration = Duration::from_secs(1);
/// Ein weiteres Drücken ohne Loslassen dazwischen ist bis zu diesem Abstand Tastenwiederholung, danach ging das Loslassen verloren
const REPEAT_GAP_MS: u64 = 1000;

const TIME_LIMIT: &str = "Die Aufnahme hat die Höchstdauer erreicht und wurde beendet. Dein Text ist gesichert und im Verlauf kopierbar.";
const LOCKED: &str = "Der Bildschirm wurde gesperrt, darum hat Tell die Aufnahme beendet. Dein Text ist gesichert und im Verlauf kopierbar.";
const SOURCE_LOST: &str = "Die Verbindung zur Diktat-Taste wurde unterbrochen, darum hat Tell die Aufnahme beendet. Dein Text ist gesichert und im Verlauf kopierbar.";
const EXCLUDED: &str = "Diese App ist vom Diktieren ausgeschlossen (excluded-apps). Tell nimmt hier nichts auf.";
const EXCLUDED_TARGET: &str = "Diese App ist vom Diktieren ausgeschlossen (excluded-apps). Dein Text ist gesichert und im Verlauf kopierbar.";
const INCOMPLETE: &str = "Die Aufnahme ist unvollständig. Dein Text wurde gesichert und ist im Verlauf kopierbar.";

/// Was von einem Diktat bleiben darf
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Retention {
    #[default]
    Normal,
    /// bleibt lokal gespeichert, geht aber nie an Agents oder Webhooks
    Private,
    /// nur im Arbeitsspeicher: kein Ton, kein Text, keine Meta-Daten, kein Webhook
    Incognito,
    /// hier wird gar nicht erst aufgenommen
    Blocked,
}

/// Entscheidung für ein Diktat, getroffen beim Start der Aufnahme
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Policy {
    /// Programm im Vordergrund, sofern feststellbar
    pub app: Option<String>,
    pub retention: Retention,
}

impl Policy {
    /// `access`: `None`, wenn die Freigaben da sind, sich aber nicht lesen lassen. Im Zweifel geschützt: eine unbekannte App
    /// könnte eine der geschützten oder ausgeschlossenen sein.
    pub fn decide(access: Option<&Access>, cfg: &Config, app: Option<String>) -> Self {
        let excluded = app.as_deref().is_some_and(|a| history::app_names(a).iter().any(|n| profiles::is_excluded(cfg, n)));
        let protected = match (access, app.as_deref()) {
            (None, _) => true,
            (Some(a), Some(app)) => a.is_protected_app(Some(app), None),
            (Some(a), None) => !a.protected_apps.is_empty() || !profiles::excluded_apps(cfg).is_empty(),
        };
        let retention = if excluded {
            Retention::Blocked
        } else if cfg.bool("incognito") {
            Retention::Incognito
        } else if protected {
            Retention::Private
        } else {
            Retention::Normal
        };
        Self { app, retention }
    }
}

/// Einstellungen, die der Dienst je Diktat neu fragt: eine Änderung gilt ab dem nächsten Tastendruck
pub struct Rules {
    pub policy: Box<dyn Fn() -> Policy + Send + Sync>,
    /// Nachbearbeitung für (Rohtext, Ziel-App); ersetzt `Services::post`
    pub post: Box<dyn Fn(&str, Option<&str>) -> String + Send + Sync>,
    pub activation_mode: Box<dyn Fn() -> ActivationMode + Send + Sync>,
    pub screen_locked: Box<dyn Fn() -> bool + Send + Sync>,
    /// schließt ein warm gehaltenes Mikrofon sofort (z. B. nach Bildschirmsperre)
    pub close_mic: Option<Box<dyn Fn() + Send + Sync>>,
    /// normalerweise `MAX_RECORDING`
    pub max_recording: Duration,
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

const INCOGNITO_NOT_PASTED: &str = "Einfügen ging nicht. Inkognito speichert nichts: Bis zum nächsten Diktat holt „Letztes Diktat hier einfügen“ im Verlauf den Text aus dem Arbeitsspeicher.";
const INCOGNITO_HELD_BACK: &str = "Die Aufnahme endete ohne dich, darum wurde nichts eingefügt. Inkognito speichert nichts: Bis zum nächsten Diktat holt „Letztes Diktat hier einfügen“ im Verlauf den Text aus dem Arbeitsspeicher.";
const HUNG_INCOGNITO: &str = "Die Erkennung hängt, Tell startet neu. Inkognito sichert keine Aufnahme, bitte diktiere noch einmal.";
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
    recording: Option<RecordingStatus>,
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

struct RecordingStatus {
    started: Instant,
    cancel_until: Option<Instant>,
}

/// Laufende Aufnahme: auf der Platte oder (Inkognito) nur im Arbeitsspeicher
enum Tape {
    /// mit dem Pfad der Meta-Daten, sofern welche geschrieben wurden
    Disk(SafeRecorder, Option<PathBuf>),
    Ram { pcm: Vec<i16>, partial: bool },
}

/// Fertige Aufnahme
enum Take {
    Disk(Recording),
    Ram { pcm: Vec<i16>, partial: bool },
}

impl Tape {
    fn write_block(&mut self, pcm: &[i16]) -> Result<(), RecorderError> {
        match self {
            Tape::Disk(rec, _) => rec.write_block(pcm),
            Tape::Ram { pcm: all, .. } => {
                all.extend_from_slice(pcm);
                Ok(())
            }
        }
    }

    fn mark_partial(&mut self) {
        match self {
            Tape::Disk(rec, _) => rec.mark_partial(),
            Tape::Ram { partial, .. } => *partial = true,
        }
    }

    fn samples(&self) -> u64 {
        match self {
            Tape::Disk(rec, _) => rec.samples(),
            Tape::Ram { pcm, .. } => pcm.len() as u64,
        }
    }

    fn failed(&self) -> bool {
        matches!(self, Tape::Disk(rec, _) if rec.failure().is_some())
    }

    fn finish(self) -> Result<Take, RecorderError> {
        match self {
            Tape::Disk(rec, meta) => rec.finish().map(|r| {
                Self::rename_meta(meta, &r);
                Take::Disk(r)
            }),
            Tape::Ram { pcm, partial } => Ok(Take::Ram { pcm, partial }),
        }
    }

    /// Esc: Längeres bleibt auf der Platte zum Nachholen, im Arbeitsspeicher nichts
    fn abort(self) -> Result<(), RecorderError> {
        let Tape::Disk(rec, meta) = self else { return Ok(()) };
        match rec.abort()? {
            Some(r) => Self::rename_meta(meta, &r),
            None => Self::forget_meta(meta),
        }
        Ok(())
    }

    fn discard(self) {
        if let Tape::Disk(rec, meta) = self {
            rec.discard();
            Self::forget_meta(meta);
        }
    }

    /// Die fertige Aufnahme kann anders heißen als beim Start (`-teil`, `-aborted`)
    fn rename_meta(meta: Option<PathBuf>, r: &Recording) {
        if let Some(old) = meta {
            let _ = std::fs::rename(&old, old.with_file_name(format!("{}.meta.json", r.id)));
        }
    }

    fn forget_meta(meta: Option<PathBuf>) {
        if let Some(path) = meta {
            let _ = std::fs::remove_file(path);
        }
    }
}

impl Take {
    fn partial(&self) -> bool {
        match self {
            Take::Disk(r) => r.partial(),
            Take::Ram { partial, .. } => *partial,
        }
    }

    fn seconds(&self) -> f64 {
        match self {
            Take::Disk(r) => r.seconds(),
            Take::Ram { pcm, .. } => pcm.len() as f64 / RATE as f64,
        }
    }
}

/// Diktat-Tasten aller Quellen (Auslöser-Socket, X11) an einer gemeinsamen Zustandsmaschine
struct Keys {
    engine: ActivationEngine,
    /// je Taste: Kennung des letzten echten Drucks und Zeit des letzten Drücken-Ereignisses
    presses: HashMap<TriggerId, (u64, u64)>,
    next_press: u64,
    /// Aufnahme, die per Taste begann, samt Quelle (`follow`). Nur die darf eine Taste oder ihr Verbindungsabbruch beenden.
    recording: Option<u64>,
    source: Option<u64>,
}

struct Live {
    policy: Policy,
    /// fällt mit der Aufnahme weg und beendet damit ihren Wächter
    _alive: Sender<()>,
    escape: EscapeGuard,
    binding: Option<EscapeBinding>,
    /// Eindeutige Nummer dieser Aufnahme (`start` meldet sie zurück): nur wer sie kennt, darf genau diese beenden
    seq: u64,
    /// Aufnahme-ID des Recorders (Basisname, vor einem eventuellen `-teil`)
    rec_id: String,
    started: Instant,
    recorder: Arc<Mutex<Option<Tape>>>,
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
    /// liegt die Aufnahme auf der Platte?
    saved: bool,
}

struct Job {
    recording: Take,
    /// Basisname der Aufnahme beim Start (für `live_ids`)
    base: String,
    policy: Policy,
    /// Grund, den Text nur zu sichern statt ihn einzufügen
    hold_back: Option<&'static str>,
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
    next_source: AtomicU64,
    on_dictation: OnceLock<DictationHook>,
    escape_backend: OnceLock<(HotkeyBackend, Arc<dyn CommandRunner>)>,
    rules: OnceLock<Rules>,
    keys: Mutex<Keys>,
    /// Nullpunkt der Tastenzeiten
    epoch: Instant,
    /// Inkognito-Text, der sich nicht einfügen ließ: nur im Arbeitsspeicher, höchstens bis zum nächsten Diktat
    unsaved: Mutex<Option<Unsaved>>,
    /// Rettungskarte der Oberfläche: das jüngste Diktat, das nicht im Zielfeld ankam
    rescue: Mutex<Option<Rescued>>,
    /// Name der zuletzt vergebenen Karte (`Rescued::at_ms`)
    last_card: Mutex<u64>,
    /// Höchstens ein `insert_last` zur Zeit (Doppelklick, zwei offene Fenster)
    inserting: Mutex<()>,
}

/// Inkognito-Text samt dem Namen seiner Karte: wer Karte A verwirft oder einfügt, nimmt nie den Text von Karte B mit
#[derive(Debug, Clone, PartialEq, Eq)]
struct Unsaved {
    at_ms: u64,
    text: String,
}

/// Ein nicht zugestelltes Diktat. Der Text bleibt, wo er liegt: im Verlauf (`id`) oder bei Inkognito (`id` leer) in `unsaved`.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Rescued {
    id: String,
    /// `partial`, `focus_changed`, `focus_lost_midway` oder `not_delivered`
    cause: &'static str,
    /// Millisekunden seit 1970, zugleich der Name dieser Karte ([`Shared::card_name`]: nie zweimal vergeben)
    at_ms: u64,
}

impl Rescued {
    fn new(at_ms: u64, id: &str, partial: bool, source: Option<&InjectError>) -> Self {
        let cause = match source {
            _ if partial => "partial",
            Some(InjectError::Aborted(_)) => "focus_changed",
            Some(InjectError::MaybePartial(_)) => "focus_lost_midway",
            _ => "not_delivered",
        };
        Self { id: id.into(), cause, at_ms }
    }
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
        let activity = if s.recording.is_some() { "recording" } else if s.delivering > 0 { "transcribing" } else { "idle" };
        let hotkey = s.hotkey.as_ref().map(|(ok, detail)| json!({"ok": ok, "detail": detail}));
        json!({"ok": true, "state": activity, "seconds": s.recording.as_ref().map(|r| r.started.elapsed().as_secs_f64()).unwrap_or(0.0),
               "cancel_hint_seconds": s.recording.as_ref().and_then(|r| r.cancel_until)
                   .and_then(|until| until.checked_duration_since(Instant::now())).map(|t| t.as_secs_f64()),
               "level": s.level, "model": model, "model_error": error, "pid": std::process::id(), "version": env!("CARGO_PKG_VERSION"),
               "model_loaded": loaded, "hotkey": hotkey, "recovering": s.recovering})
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
        let policy = self.rules.get().map(|r| (r.policy)()).unwrap_or_default();
        let refused = match policy.retention {
            Retention::Blocked => Some(("excluded_app", EXCLUDED)),
            // ohne Erkennung wäre das Gesprochene verloren: es gibt ja keine Aufnahme zum Nachholen
            Retention::Incognito if matches!(self.state().model, Model::Failed(_)) => {
                Some(("model_unavailable", "Die Spracherkennung ist nicht geladen, und Inkognito sichert keine Aufnahme. Darum nimmt Tell jetzt nichts auf."))
            }
            _ => None,
        };
        if let Some((code, message)) = refused {
            (self.notify)(message);
            return fail(code, message);
        }
        *self.unsaved.lock().unwrap() = None;
        self.rescue.lock().unwrap().take_if(|r| r.id.is_empty());
        let seq = self.next_recording.fetch_add(1, Ordering::Relaxed) + 1;
        match self.open_live(seq, policy) {
            Ok(l) => {
                let started = l.started;
                *live = Some(l);
                self.update(|s| s.recording = Some(RecordingStatus { started, cancel_until: None }));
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

    /// Aufnahme anlegen, samt Meta-Daten: sie beginnt immer fail-closed (`private: true`) und wird erst nach bestandener
    /// Zielprüfung beim Loslassen freigegeben. Bei Absturz, `finish()`-Fehler oder Schreibfehler bleibt sie dauerhaft geschützt.
    fn open_tape(&self, seq: u64, policy: &Policy) -> Result<(String, Tape), String> {
        if policy.retention == Retention::Incognito {
            return Ok((format!("inkognito-{seq}"), Tape::Ram { pcm: Vec::new(), partial: false }));
        }
        let unwritable = "Die Aufnahme lässt sich nicht speichern. Prüfe den freien Speicherplatz.";
        let rec = self.store.start(RATE).map_err(|_| unwritable.to_string())?;
        let id = rec.id().to_string();
        let mut meta = None;
        if self.rules.get().is_some() {
            match history::write_meta(self.store.dir(), &id, policy.app.as_deref(), true) {
                Ok(()) => meta = Some(self.store.dir().join(format!("{id}.meta.json"))),
                Err(_) => {
                    rec.discard();
                    return Err(unwritable.into());
                }
            }
        }
        Ok((id, Tape::Disk(rec, meta)))
    }

    /// Beendet die Aufnahme nach der Höchstdauer oder sobald der Bildschirm gesperrt wird (auch bei Toggle oder eingerastetem
    /// Auto). Der Text wird dann nur gesichert: niemand hat losgelassen, also weiß niemand, wohin er gehört.
    fn guard(self: &Arc<Self>, seq: u64, started: Instant, alive: Receiver<()>) {
        let shared = Arc::downgrade(self);
        let limit = self.rules.get().map_or(MAX_RECORDING, |r| r.max_recording);
        let poll = if self.rules.get().is_some() { LOCK_POLL } else { limit };
        std::thread::spawn(move || loop {
            let left = limit.saturating_sub(started.elapsed());
            if !left.is_zero() && alive.recv_timeout(left.min(poll)) != Err(RecvTimeoutError::Timeout) {
                return;
            }
            let Some(s) = shared.upgrade() else { return };
            let reason = if started.elapsed() >= limit {
                TIME_LIMIT
            } else if s.rules.get().is_some_and(|r| (r.screen_locked)()) {
                LOCKED
            } else {
                continue;
            };
            s.finish(s.release_with(Some(seq), Some(reason)));
            return;
        });
    }

    fn post(&self, raw: &str, app: Option<&str>) -> String {
        match self.rules.get() {
            Some(r) => (r.post)(raw, app),
            None => (self.post)(raw),
        }
    }

    fn open_live(self: &Arc<Self>, seq: u64, policy: Policy) -> Result<Live, String> {
        let (rec_id, rec) = self.open_tape(seq, &policy)?;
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
        let since = Instant::now();
        let binding = self.escape_backend.get().and_then(|(backend, runner)| {
            let weak = Arc::downgrade(self);
            EscapeBinding::bind(backend, runner, seq, move |edge| {
                if let Some(shared) = weak.upgrade() {
                    shared.escape(seq, edge, Instant::now());
                }
            })
        });
        let (alive, ended) = channel();
        self.guard(seq, since, ended);
        Ok(Live { policy, _alive: alive, seq, rec_id, started: since, recorder, stop: started.stop, pre_roll: started.pre_roll, speech, early,
                  escape: EscapeGuard::default(), binding })
    }

    /// Aufnahme beenden und die WAV abschließen. `None`: es war kein Ton drin, der Text enthalten könnte.
    fn close_live(&self, live: Live) -> Result<Option<(Take, JoinHandle<Early>)>, String> {
        let held = live.started.elapsed();
        let stopped = (live.stop)();
        drop(live.binding);
        let mut recorder = live.recorder.lock().unwrap().take().expect("nur close_live nimmt den Recorder");
        // gesprochen = nach dem Tastendruck; der Vorpuffer allein ist kein Diktat
        let spoken = recorder.samples().saturating_sub(live.pre_roll);
        if recorder.failed() {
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
        self.release_with(only, None)
    }

    fn release_with(&self, only: Option<u64>, mut hold_back: Option<&'static str>) -> Result<Pending, Value> {
        let released = Instant::now();
        let focus = self.injector.capture_focus();
        let mut live = self.live.lock().unwrap();
        let l = live.take_if(|l| only.is_none_or(|seq| l.seq == seq)).ok_or_else(|| fail("not_recording", "Es läuft keine Aufnahme"))?;
        let base = l.rec_id.clone();
        let mut policy = l.policy.clone();
        // Aufnahme -> Verarbeitung in genau einer Zustandsänderung; kein Zwischen-Idle für die Pille.
        self.update(|s| {
            s.recording = None;
            s.level = 0.0;
            s.delivering += 1;
        });
        let closed = self.close_live(l);
        if hold_back == Some(LOCKED) {
            if let Some(close) = self.rules.get().and_then(|r| r.close_mic.as_ref()) {
                close();
            }
        }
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
                let target = self.rules.get().map(|r| (r.policy)().retention);
                if target == Some(Retention::Blocked) {
                    hold_back.get_or_insert(EXCLUDED_TARGET);
                }
                if let Take::Disk(r) = &recording {
                    // Kein Fenster zwischen Unmarkieren der laufenden und Markieren der eingereihten ID: Recovery darf das
                    // fertige Live-Diktat auch nicht in diesem Mikrosekunden-Fenster als „alt“ einordnen.
                    self.mark_live_id(&r.id);
                    self.finalize_protection(&r.id, &base, &mut policy, target);
                }
                let saved = matches!(recording, Take::Disk(_));
                let (reply, result) = channel();
                let (begun_tx, begun) = channel();
                let (paste_tx, pasting) = channel();
                let limit = self.patience + Duration::from_secs_f64(recording.seconds() * 2.0);
                self.work.push_live(Job { recording, base, policy, hold_back, early, released, focus, begun: begun_tx, paste_started: paste_tx, reply });
                Ok(Pending { result, begun, pasting, limit, saved })
            }
        }
    }

    /// Gibt eine beim Start fail-closed (`private: true`) angelegte Aufnahme erst dann für Agents und Webhooks frei, wenn
    /// sowohl Start- als auch Ziel-App normal sind und `private: false` gespeichert werden konnte. Sonst bleibt sie geschützt.
    fn finalize_protection(&self, id: &str, base: &str, policy: &mut Policy, target: Option<Retention>) {
        let Some(now) = target else { return };
        if policy.retention == Retention::Normal && now == Retention::Normal {
            if let Err(e) = history::write_meta(self.store.dir(), id, policy.app.as_deref(), false) {
                eprintln!("tell: Freigabe des Diktats nicht gespeichert (bleibt geschützt): {e}");
                policy.retention = Retention::Private;
            } else if id != base {
                let _ = history::write_meta(self.store.dir(), base, policy.app.as_deref(), false);
            }
        } else if policy.retention == Retention::Normal {
            policy.retention = Retention::Private;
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
                let message = if pending.saved { "Die Erkennung hängt, Tell startet neu. Deine Aufnahme ist gesichert." } else { HUNG_INCOGNITO };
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
                    let kept = if pending.saved { "Die Aufnahme ist gesichert." } else { "Inkognito sichert keine Aufnahme." };
                    return fail("stopping", format!("Tell wurde beendet, bevor das Diktat fertig war. {kept}"));
                }
            }
        }
    }

    fn escape(&self, seq: u64, edge: Escape, now: Instant) {
        let mut live = self.live.lock().unwrap();
        let Some(l) = live.as_mut().filter(|l| l.seq == seq) else { return };
        let Some(elapsed) = now.checked_duration_since(l.started) else { return };
        match l.escape.feed(edge, elapsed) {
            Action::Swallow => {}
            Action::Arm => {
                self.update(|s| {
                    if let Some(r) = &mut s.recording {
                        r.cancel_until = Some(now + crate::escape::WINDOW);
                    }
                });
                // X11 hat keine Layer-Shell-Pille. Den Tastenthread nicht auf notify-send warten lassen.
                if let Some((HotkeyBackend::X11, runner)) = self.escape_backend.get() {
                    let runner = runner.clone();
                    std::thread::spawn(move || {
                        let timeout = format!("--expire-time={}", crate::escape::WINDOW.as_millis());
                        let opts = RunOptions { capture: false, timeout: crate::escape::WINDOW, ..Default::default() };
                        let _ = runner.run("notify-send", &["--app-name=Tell", &timeout, "Tell", crate::escape::HINT], &opts);
                    });
                }
            }
            Action::Cancel => self.cancel(live, seq, CancelReason::Escape),
        }
    }

    fn cancel(&self, mut live: MutexGuard<'_, Option<Live>>, only: u64, reason: CancelReason) {
        let Some(l) = live.take_if(|l| l.seq == only) else { return };
        let base = l.rec_id.clone();
        let held = l.started.elapsed();
        self.update(|s| (s.recording, s.level) = (None, 0.0));
        let stopped = (l.stop)();
        drop(l.binding);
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
        if reason == CancelReason::Escape {
            let mut rec = rec;
            if stopped.is_err() {
                rec.mark_partial();
            }
            if rec.abort().is_err() {
                (self.notify)("Aufnahme nicht abgeschlossen. Tell versucht beim nächsten Start, sie zu retten.");
            }
        } else if held >= CANCEL_RESCUE_MIN_HELD && spoken >= MIN_SAMPLES && speech {
            match rec.finish() {
                Ok(Take::Ram { .. }) => {}
                Ok(Take::Disk(recording)) => {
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
                let app = history::read_meta(self.store.dir(), &rec.id).app;
                let text = self.store.transcribe_only(&rec, &gated, &|raw| self.post(raw, app.as_deref()))?;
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

    /// Name für eine neue Karte: die Uhrzeit, aber immer größer als der letzte (zwei Karten in einer Millisekunde, Uhr zurückgestellt)
    fn card_name(&self) -> u64 {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
        let mut last = self.last_card.lock().unwrap();
        *last = now.max(*last + 1);
        *last
    }

    /// Karte, deren Text es noch gibt; ein gelöschtes Diktat nimmt seine Karte mit
    fn rescue(&self) -> Option<Rescued> {
        let card = self.rescue.lock().unwrap().clone()?;
        if self.rescue_text(&card).is_some() {
            return Some(card);
        }
        self.rescue.lock().unwrap().take_if(|r| *r == card);
        None
    }

    fn rescue_text(&self, card: &Rescued) -> Option<String> {
        if card.id.is_empty() {
            return self.unsaved.lock().unwrap().as_ref().filter(|u| u.at_ms == card.at_ms).map(|u| u.text.clone());
        }
        self.store.dictation_text(Some(&card.id)).map(|(_, _, text)| text)
    }

    /// Antwort auf `rescue`: die Karte mit Text (nur über diesen Socket, nie in `status` oder `watch`)
    fn rescue_json(&self) -> Value {
        let card = self.rescue().and_then(|r| Some(json!({"id": r.id, "text": self.rescue_text(&r)?, "cause": r.cause, "at_ms": r.at_ms})));
        json!({"ok": true, "rescue": card})
    }

    /// Genau diese Karte verwerfen; eine inzwischen neuere bleibt. Bei Inkognito ist der Text damit weg.
    fn dismiss_rescue(&self, at_ms: u64) -> Value {
        let gone = self.rescue.lock().unwrap().take_if(|r| r.at_ms == at_ms);
        // Zwischen den beiden Sperren kann schon der nächste Inkognito-Text liegen: nur den eigenen löschen
        self.unsaved.lock().unwrap().take_if(|u| u.at_ms == at_ms);
        json!({"ok": true, "dismissed": gone.is_some()})
    }

    /// „Letztes Diktat hier einfügen“: den zuletzt gespeicherten Text (auch gescheitert/teilweise) bewusst an der
    /// Cursor-Position einfügen. Mit `only` (Knopf auf einer angezeigten Karte) nur genau diese Karte, nie eine andere und nie
    /// ersatzweise das jüngste Diktat.
    fn insert_last(&self, only: Option<u64>) -> Value {
        // Eine vergiftete Sperre (Panik in einem früheren Einfügen) darf das Einfügen nicht für immer schließen
        let _one = match self.inserting.try_lock() {
            Err(std::sync::TryLockError::WouldBlock) => return fail("busy", "Einfügen läuft schon"),
            Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
            Ok(g) => g,
        };
        let replaced = || fail("rescue_changed", "Diese Karte ist nicht mehr aktuell. Es wurde nichts eingefügt.");
        let card = self.rescue();
        if only.is_some() && card.as_ref().map(|r| r.at_ms) != only {
            return replaced();
        }
        let unsaved = self.unsaved.lock().unwrap().clone().filter(|u| only.is_none() || only == Some(u.at_ms));
        if let Some(Unsaved { at_ms, text }) = unsaved {
            let focus = self.injector.capture_focus();
            if self.injector.insert_at(&text, focus.as_deref()).is_err() {
                (self.notify)(INCOGNITO_NOT_PASTED);
                return fail("not_pasted", INCOGNITO_NOT_PASTED);
            }
            self.dismiss_rescue(at_ms);
            return json!({"ok": true, "text": text, "rescued": true});
        }
        // Zuerst das Diktat der Rettungskarte, auch wenn danach schon ein anderes gelang; sonst das jüngste
        let rescued = card.as_ref().and_then(|r| self.store.dictation_text(Some(&r.id)));
        let from_card = rescued.is_some();
        if only.is_some() && !from_card {
            return replaced(); // die Karte verschwand gerade eben
        }
        let Some((id, _raw, text)) = rescued.or_else(|| self.store.dictation_text(None)) else {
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
                if card.is_some() {
                    self.rescue.lock().unwrap().take_if(|r| Some(&*r) == card.as_ref());
                }
                json!({"ok": true, "id": id, "text": text, "rescued": from_card})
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
        let Job { recording, base, policy, hold_back, early, released, focus, begun, paste_started, reply } = job;
        let pasting = Mutex::new(None);
        let paste_tx = Mutex::new(Some(paste_started));
        let focused = FocusInjector { inner: &*self.injector, focus: focus.as_deref() };
        // Teilaufnahmen nie blind ins fokussierte Fenster tippen: Text sichern und im Verlauf anbieten (wie Windows).
        let reason = hold_back.or(recording.partial().then_some(INCOMPLETE));
        let store_only = StoreOnlyInjector { inner: &focused, reason: reason.unwrap_or_default() };
        let chosen: &dyn TextInjector = if reason.is_some() { &store_only } else { &focused };
        let injector = Timed { inner: chosen, at: &pasting, paste_started: &paste_tx };
        let _ = begun.send(());
        let early = early.join().ok();
        // vor dem Loslassen schon erkannte Sekunden (zeigt, dass die Vorab-Erkennung lief)
        let early_seconds = early.as_ref().map(|e| e.samples() as f64 / RATE as f64).unwrap_or(0.0);
        let post = |raw: &str| self.post(raw, policy.app.as_deref());
        let recording = match recording {
            Take::Disk(r) => r,
            Take::Ram { pcm, partial } => {
                let (mut answer, hung) = self.deliver_from_memory(&pcm, early, &post, &injector, reason.is_some(), partial);
                answer["seconds"] = json!(pcm.len() as f64 / RATE as f64);
                answer["incognito"] = json!(true);
                if partial {
                    answer["partial"] = json!(true);
                }
                eprintln!("tell: Diktat ohne Speichern (inkognito): {}", answer["error"]["code"].as_str().unwrap_or("eingefügt"));
                self.unmark_live_id(&base);
                self.update(|s| s.delivering -= 1);
                let _ = reply.send(answer);
                if hung {
                    self.give_up_hung_engine(false);
                }
                self.restart_if_idle();
                return;
            }
        };
        let mut second_run_hung = false;
        let result = self.engine().map(|engine| {
            // Zeitgrenze je Stück um die innere Engine; das Tor hält die ganze Erkennung (Vorrang vor der Vorab-Erkennung)
            let dog = Arc::new(Watchdog::new(engine, self.patience));
            let asr = Continued::new(dog.clone(), early);
            let delivered = self.store.deliver(&recording, &Gated::new(&asr, &self.gate), &post, &injector);
            second_run_hung = dog.hung();
            delivered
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
                *self.rescue.lock().unwrap() = Some(Rescued::new(self.card_name(), &recording.id, recording.partial(), Some(&source)));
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
            Ok(Err(DeliverError::NotUnderstood { .. })) => {
                (self.notify)("Nicht verstanden. Die Aufnahme ist gesichert.");
                fail("not_understood", "Nicht verstanden. Die Aufnahme ist gesichert.")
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
        self.unmark_live_id(&base);
        self.unmark_live_id(&recording.id);
        // `stuck` im selben Schritt wie das Ende der Zustellung: `run` wartet darauf und entscheidet danach über den Neustart
        self.update(|s| {
            s.delivering -= 1;
            s.stuck |= stuck;
        });
        let _ = reply.send(answer);
        if let (Some((id, text)), Some(hook), Retention::Normal) = (saved, self.on_dictation.get(), policy.retention) {
            hook(&id, &text);
        }
        // Hing nur der zweite Lauf (`with_pause_rerun`), ist der Text da, die Engine aber verbraucht
        if hung || second_run_hung {
            self.give_up_hung_engine(stuck);
        }
        self.restart_if_idle();
    }

    /// Inkognito: erkennen und einfügen, ohne dass Ton, Text oder Meta-Daten je die Platte berühren. Antwort und ob die
    /// Erkennung hing. Lässt sich der Text nicht einfügen, bleibt er für `insert_last` im Arbeitsspeicher.
    fn deliver_from_memory(&self, pcm: &[i16], early: Option<Early>, post: &dyn Fn(&str) -> String, injector: &dyn TextInjector, held_back: bool, partial: bool) -> (Value, bool) {
        let mut second_run_hung = false;
        let recognized = self.engine().and_then(|engine| {
            let dog = Arc::new(Watchdog::new(engine, self.patience));
            let asr = Continued::new(dog.clone(), early);
            let asr = Gated::new(&asr, &self.gate);
            let raw = asr.transcribe_in_memory(pcm.len() as u64, RATE).unwrap_or_else(|| {
                let samples: Vec<f32> = pcm.iter().map(|s| *s as f32 / 32_768.0).collect();
                crate::asr::transcribe_long(&asr, &samples, RATE)
            });
            second_run_hung = dog.hung();
            let raw = raw?;
            Ok(AsrOutcome::judge(Ok(&raw), &asr.languages(), || false))
        });
        let (code, message) = match recognized.map(|o| (o.status != AsrStatus::NotUnderstood).then(|| post(&o.text))) {
            Ok(Some(text)) if !text.trim().is_empty() => {
                let pasted = injector.insert(&text);
                // eine Warnung des Einfügens gehört zu diesem Diktat, ihr Text spricht aber vom Verlauf
                let _ = self.injector.take_warning();
                let Err(source) = pasted else {
                    return (json!({"ok": true, "text": text}), second_run_hung);
                };
                let at_ms = self.card_name();
                *self.unsaved.lock().unwrap() = Some(Unsaved { at_ms, text: text.clone() });
                *self.rescue.lock().unwrap() = Some(Rescued::new(at_ms, "", partial, Some(&source)));
                let message = if held_back { INCOGNITO_HELD_BACK } else { INCOGNITO_NOT_PASTED };
                (self.notify)(message);
                let mut answer = fail("not_pasted", message);
                answer["text"] = json!(text);
                return (answer, second_run_hung);
            }
            Ok(None) => ("not_understood", "Nicht verstanden. Inkognito sichert keine Aufnahme, bitte diktiere noch einmal."),
            Ok(Some(_)) => ("nothing_recognized", "Nichts erkannt. Inkognito sichert keine Aufnahme."),
            Err(AsrError::Hung(_)) => ("hung", HUNG_INCOGNITO),
            Err(_) => ("transcribe_failed", "Das Diktat ist fehlgeschlagen. Inkognito sichert keine Aufnahme, bitte diktiere noch einmal."),
        };
        (self.notify)(message);
        (fail(code, message), code == "hung" || second_run_hung)
    }

    // MARK: Tasten

    /// Ein Tastenereignis durch die Zustandsmaschine schicken und ihre Aktionen ausführen
    fn key(self: &Arc<Self>, source: u64, e: &HotkeyEvent, at: Instant) {
        let at_ms = at.saturating_duration_since(self.epoch).as_millis() as u64;
        let trigger = e.trigger;
        let mut keys = self.keys.lock().unwrap();
        // Esc, `tell dictate stop`, Zeitgrenze oder Mikrofonausfall beenden eine Aufnahme an der Taste vorbei. Sonst hielte die
        // Maschine sie für laufend, und der nächste Druck stoppte nichts, statt eine neue zu beginnen.
        let running = self.live.lock().unwrap().as_ref().map(|l| l.seq);
        if keys.recording.is_some() && keys.recording != running {
            keys.recording = None;
            keys.source = None;
            keys.engine.abort();
        }
        let inputs = if e.pressed {
            let repeat = keys.presses.get(&trigger).filter(|(_, last)| keys.engine.is_down(trigger) && at_ms.saturating_sub(*last) < REPEAT_GAP_MS).map(|(id, _)| *id);
            let id = repeat.unwrap_or_else(|| {
                keys.next_press += 1;
                keys.next_press
            });
            keys.presses.insert(trigger, (id, at_ms));
            let mode = self.rules.get().map_or(ActivationMode::Hold, |r| (r.activation_mode)());
            keys.engine.set_mode(mode);
            vec![Input::Press { trigger, id, at_ms }]
        } else {
            let Some(&(id, _)) = keys.presses.get(&trigger) else { return };
            // der Abbruch (AltGr+Q) ist zugleich das letzte Ereignis dieses Drucks
            let cancel = e.cancelled.then_some(Input::Cancel { trigger, id, kind: CancelKind::Chord });
            cancel.into_iter().chain([Input::Release { trigger, id, at_ms }]).collect()
        };
        for input in inputs {
            for action in keys.engine.handle(input) {
                match action {
                    activation::Action::Start(_) => {
                        keys.recording = self.start()["recording_id"].as_u64();
                        if keys.recording.is_some() {
                            keys.source = Some(source);
                        } else {
                            keys.source = None;
                            keys.engine.abort();
                        }
                    }
                    activation::Action::Stop { .. } => {
                        keys.source = None;
                        if let Some(seq) = keys.recording.take() {
                            let (s, released) = (self.clone(), self.release(Some(seq)));
                            std::thread::spawn(move || s.finish(released));
                        }
                    }
                    activation::Action::Cancel { .. } => {
                        keys.source = None;
                        if let Some(seq) = keys.recording.take() {
                            self.cancel(self.live.lock().unwrap(), seq, CancelReason::Chord);
                        }
                    }
                }
            }
        }
    }

    /// Tastenquelle abgebrochen (z. B. X11-Verbindung weg): jede von dieser Quelle gestartete Aufnahme (gehalten, eingerastet
    /// oder umgeschaltet) sofort beenden und sichern, ohne blind einzufügen.
    fn key_source_lost(self: &Arc<Self>, source: u64) {
        let seq = {
            let mut keys = self.keys.lock().unwrap();
            if keys.source != Some(source) {
                return;
            }
            keys.source = None;
            keys.engine.abort();
            keys.recording.take()
        };
        if let Some(seq) = seq {
            let released = self.release_with(Some(seq), Some(SOURCE_LOST));
            self.finish(released);
        }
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
            Some("escape") => match (request["recording_id"].as_u64(), request["down"].as_bool()) {
                (Some(seq), Some(down)) => {
                    self.escape(seq, if down { Escape::Down } else { Escape::Up }, Instant::now());
                    json!({"ok": true})
                }
                _ => fail("bad_request", "Esc braucht recording_id und down"),
            },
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
            Some("insert_last") => match &request["at_ms"] {
                Value::Null => self.insert_last(None),
                at_ms => at_ms.as_u64().map_or_else(|| fail("bad_request", "at_ms nennt eine Karte"), |at_ms| self.insert_last(Some(at_ms))),
            },
            Some("rescue") => self.rescue_json(),
            Some("rescue_dismiss") => match request["at_ms"].as_u64() {
                Some(at_ms) => self.dismiss_rescue(at_ms),
                None => fail("bad_request", "rescue_dismiss braucht at_ms"),
            },
            Some("watch") => return self.watch(&stream),
            _ => fail("bad_request", "Erwartet: {\"cmd\": \"status|start|stop|toggle|restart|recover|insert_last|rescue|rescue_dismiss|watch\"}"),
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

/// Teilaufnahmen und von selbst beendete Aufnahmen werden nur gespeichert, nie automatisch eingefügt.
struct StoreOnlyInjector<'a> {
    inner: &'a dyn TextInjector,
    reason: &'static str,
}

impl TextInjector for StoreOnlyInjector<'_> {
    fn name(&self) -> &'static str {
        self.inner.name()
    }
    fn insert(&self, _text: &str) -> Result<(), InjectError> {
        Err(InjectError::Unsupported(self.reason.into()))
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
        // Aufnahmen in Quarantäne (die Erkennung hing an ihnen) und nicht verstandene nie automatisch: jeder Neustart hinge
        // sonst wieder oder hörte dasselbe noch einmal
        let backlog: Vec<String> = RecordingStore::new(services.recordings.clone())
            .recover()
            .unwrap_or_default()
            .into_iter()
            .filter(|p| p.auto_recover())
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
            next_source: AtomicU64::new(0),
            on_dictation: OnceLock::new(),
            escape_backend: OnceLock::new(),
            rules: OnceLock::new(),
            keys: Mutex::new(Keys { engine: ActivationEngine::new(ActivationMode::Hold), presses: HashMap::new(), next_press: 0, recording: None, source: None }),
            epoch: Instant::now(),
            unsaved: Mutex::default(),
            rescue: Mutex::default(),
            last_card: Mutex::default(),
            inserting: Mutex::default(),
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

    /// Legt vor `run` einmalig fest, wie Esc gebunden und der Abbruchhinweis angezeigt wird.
    pub fn set_escape_backend(&self, backend: HotkeyBackend, runner: Arc<dyn CommandRunner>) {
        if backend == HotkeyBackend::Hyprland {
            EscapeBinding::clear_hyprland(&*runner);
        }
        let _ = self.shared.escape_backend.set((backend, runner));
    }

    /// Meldet jedes erkannte und gespeicherte Diktat (ID, Text), etwa an die Webhooks. Einmal setzen, vor `run`.
    pub fn set_dictation_hook(&self, hook: DictationHook) {
        let _ = self.shared.on_dictation.set(hook);
    }

    /// Regeln je Diktat (Ziel-App, Inkognito, Stil, Tastenmodus, Zeitgrenze). Einmal setzen, vor `run`. Ohne sie gilt: alles
    /// speichern, halten zum Sprechen, `MAX_RECORDING`.
    pub fn set_rules(&self, rules: Rules) {
        let _ = self.shared.rules.set(rules);
    }

    pub fn stopper(&self) -> Stopper {
        Stopper(self.shared.clone())
    }

    /// Meldet, ob die eigene Diktat-Taste belegt ist (X11), für `status` und `tell doctor`
    pub fn hotkey_reporter(&self) -> HotkeyReporter {
        HotkeyReporter(self.shared.clone())
    }

    /// Tasten einer Quelle. Mehrere Quellen teilen sich eine Aufnahme; den Modus (`auto`, `toggle`, `hold`) nennen die `Rules`.
    pub fn follow(&self, events: Receiver<HotkeyEvent>) {
        // Die Zeit zählt ab der Ankunft: das Öffnen des Mikrofons darf ein kurzes Antippen nicht zum Halten strecken.
        let (stamped, queue) = channel();
        std::thread::spawn(move || events.into_iter().map(|e| (e, Instant::now())).try_for_each(|e| stamped.send(e)));
        let source = self.shared.next_source.fetch_add(1, Ordering::Relaxed) + 1;
        let s = self.shared.clone();
        std::thread::spawn(move || {
            for (e, at) in queue.into_iter().filter(|(e, _)| e.trigger != TriggerId::Appshot) {
                s.key(source, &e, at);
            }
            // Die Quelle ist weg (z. B. X-Server beendet): egal ob die Taste noch gehalten war oder eingerastet lief, kommt
            // von hier kein Ende mehr. Die Aufnahme wird sofort beendet und gesichert.
            s.key_source_lost(source);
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
            s.update(|st| (st.recording, st.level) = (None, 0.0));
        }
        match open.map(|l| s.close_live(l)) {
            Some(Ok(Some((Take::Disk(_), _)))) => (s.notify)("Tell wurde beendet. Deine Aufnahme ist gesichert."),
            Some(Ok(Some((Take::Ram { .. }, _)))) => (s.notify)("Tell wurde beendet. Inkognito sichert keine Aufnahme."),
            _ => {}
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
