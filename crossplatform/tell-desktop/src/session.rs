//! Eine Aufnahme vom Tastendruck bis zur fertigen WAV. Das Mikrofon schreibt direkt in den `SafeRecorder`, also liegt jede
//! Sekunde schon während der Aufnahme auf der Platte. Mit `with_early` erkennt ein eigener Thread schon während des Sprechens
//! (wie der Linux-Dienst); `deliver_guarded` erkennt danach nur den Rest. Beide teilen sich ein `DecodeGate` (nie zwei
//! Erkennungen gleichzeitig, die Zustellung hat Vorrang), und jedes Stück (höchstens 30 s) hat seine eigene Zeitgrenze, damit
//! eine hängende Erkennung kein späteres Diktat blockiert. Die Zustellung (Erkennung, Nachbearbeitung, Einfügen) übernimmt
//! `RecordingStore::deliver`.

use crate::insert::{InsertOs, Outcome, SafeInjector, Target, NOTICE_HISTORY_ONLY};
use crate::rescue::RescueCause;
use crate::server::RpcError;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime};
use tell_core::asr::{AsrEngine, AsrError, Continued, DecodeGate, Early, Gated, SharedEngine, Watchdog};
use tell_core::config::Config;
use tell_core::glossary::{GlossaryData, GlossaryStore, Learned};
use tell_core::home::Paths;
use tell_core::pipeline::{self, FinishOptions, PostprocessStyle};
use tell_core::platform::{TextInjector, TriggerId};
use tell_core::recorder::{DeliverError, RawText, Recording, RecordingStore, SafeRecorder};
use tell_core::snippets::{self, PlaceholderValues, Snippet, SnippetStore};

pub const SAMPLE_RATE: u32 = 16_000;
/// Kürzere Tastendrücke sind kein Diktat und werden verworfen (gezählt ohne Vorpuffer)
pub const MIN_SECONDS: f64 = 0.3;
/// So lange darf die Erkennung zusätzlich zur doppelten Aufnahmelänge brauchen (wie der Linux-Dienst)
pub const PATIENCE: Duration = Duration::from_secs(120);

/// Liefert die geladene Erkennung für die Vorab-Erkennung, `None` solange sie lädt
pub type EngineSource = Arc<dyn Fn() -> Option<SharedEngine> + Send + Sync>;

/// Mikrofon, das Blöcke (16 kHz, mono, 16 Bit) in den übergebenen Recorder schreibt, bis `stop` ihn zurückgibt
pub trait MicCapture {
    /// `tap` bekommt jeden geschriebenen Block zusätzlich (Vorab-Erkennung) und fällt mit dem Ende der Aufnahme. `Ok`: so viele
    /// Samples Vorpuffer (vor dem Tastendruck) kamen als Erstes. Im Fehlerfall kommt der Recorder zurück, sofern er noch
    /// greifbar ist.
    fn start(&mut self, recorder: SafeRecorder, tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)>;
    /// Liefert den Recorder mit allen bis dahin geschriebenen Blöcken; der Text beschreibt einen Abbruch mittendrin.
    fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)>;
    /// Expliziter Abbruch (AltGr+Q, Pille-×): Mikrofon stoppen, Vorpuffer-Ring leeren und keinen neuen Warmbetrieb starten.
    fn cancel_capture(&mut self) -> Option<(SafeRecorder, Option<String>)> {
        self.stop()
    }
    /// Nach einem verworfenen Kurztipp: Ring leeren und den Warmbetrieb beenden.
    fn discard_warm(&mut self) {}
}

/// Bindung einer Aufnahme an `(trigger_id, recording_id)`: Start, Release und Cancel desselben Tastendrucks tragen genau
/// diese Kombination. Ein verspätetes Ereignis eines älteren Drucks hat eine andere Kennung und wird ignoriert.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RecordingBinding {
    pub trigger_id: TriggerId,
    pub recording_id: u64,
}

impl RecordingBinding {
    pub fn new(trigger_id: TriggerId, recording_id: u64) -> Self {
        Self { trigger_id, recording_id }
    }
}

#[derive(Debug, PartialEq)]
pub enum Released {
    /// Kein Diktat lief
    Idle,
    TooShort,
    /// Physikalisch gehalten, aber kein einziges frisches Sample erhalten (nur alter Vorpuffer oder Stille)
    NoAudio,
    Ready(Recording),
    /// Die Aufnahme ist gesichert, aber unvollständig (Mikrofon fiel aus); sie wird trotzdem zugestellt.
    ReadyWithWarning(Recording, String),
    Failed(String),
}

pub const NO_AUDIO_NOTICE: &str = "Kein Ton aufgenommen – bitte erneut diktieren";

pub struct Session<C: MicCapture> {
    store: RecordingStore,
    capture: C,
    recording: bool,
    active_binding: Option<RecordingBinding>,
    pre_roll: u64,
    source: Option<(EngineSource, Arc<DecodeGate>)>,
    patience: Duration,
    early: Option<JoinHandle<Early>>,
    early_finish: Option<Arc<AtomicBool>>,
}

impl<C: MicCapture> Session<C> {
    pub fn new(store: RecordingStore, capture: C) -> Self {
        Self {
            store,
            capture,
            recording: false,
            active_binding: None,
            pre_roll: 0,
            source: None,
            patience: PATIENCE,
            early: None,
            early_finish: None,
        }
    }

    /// Zeitgrenze je Stück der Vorab-Erkennung (Standard `PATIENCE`)
    pub fn with_patience(mut self, patience: Duration) -> Self {
        self.patience = patience;
        self
    }

    /// Schon während der Aufnahme erkennen, nur wenn `gate` frei ist (dasselbe Tor wie bei `deliver_guarded`). Jedes Stück
    /// läuft mit Zeitgrenze, eine hängende Erkennung hält also auch das Abholen der Stücke nicht auf.
    pub fn with_early(mut self, source: EngineSource, gate: Arc<DecodeGate>) -> Self {
        self.source = Some((source, gate));
        self
    }

    /// Die Vorab-Erkennung der zuletzt beendeten Aufnahme (nach `Released::Ready…`), für `deliver_guarded`
    pub fn take_early(&mut self) -> Option<JoinHandle<Early>> {
        self.early.take()
    }

    pub fn is_recording(&self) -> bool {
        self.recording
    }

    pub fn active_binding(&self) -> Option<RecordingBinding> {
        self.active_binding
    }

    pub fn press(&mut self) -> Result<(), String> {
        self.press_inner(None)
    }

    /// Aufnahme für genau diese `(trigger_id, recording_id)` beginnen.
    pub fn press_bound(&mut self, binding: RecordingBinding) -> Result<(), String> {
        self.press_inner(Some(binding))
    }

    fn press_inner(&mut self, binding: Option<RecordingBinding>) -> Result<(), String> {
        if self.recording {
            return Ok(());
        }
        let recorder = self.store.start(SAMPLE_RATE).map_err(|e| format!("Aufnahme lässt sich nicht anlegen: {e}"))?;
        let (tap, early, finish) = match &self.source {
            Some((source, gate)) => {
                let (source, patience) = (source.clone(), self.patience);
                let guarded = move || source().map(|e| Arc::new(Watchdog::new(e, patience)) as SharedEngine);
                let finish = Arc::new(AtomicBool::new(false));
                let (tx, handle) = Early::spawn_with_finish(guarded, SAMPLE_RATE, Some(gate.clone()), finish.clone());
                (Some(tx), Some(handle), Some(finish))
            }
            None => (None, None, None),
        };
        match self.capture.start(recorder, tap) {
            Ok(pre_roll) => {
                (self.recording, self.active_binding, self.pre_roll, self.early, self.early_finish) =
                    (true, binding, pre_roll, early, finish);
                Ok(())
            }
            Err((recorder, e)) => {
                if let Some(f) = finish {
                    f.store(true, Ordering::SeqCst);
                }
                if let Some(r) = recorder {
                    r.discard();
                }
                self.early = None;
                self.early_finish = None;
                Err(e)
            }
        }
    }

    pub fn release(&mut self) -> Released {
        self.active_binding = None;
        self.release_inner(None)
    }

    /// Nur das Loslassen genau dieser Bindung beendet die Aufnahme; ein verspätetes älteres Release ist `Idle`.
    pub fn release_bound(&mut self, binding: RecordingBinding) -> Released {
        self.release_bound_at(binding, None)
    }

    /// Wie `release_bound`, zusätzlich mit der physischen Haltedauer aus den Hook-Zeitstempeln. Ein lauter gehaltener
    /// Tastendruck mit fehlendem frischem Ton ist kein stiller Kurztipp, sondern bekommt die ehrliche Leer-Meldung.
    pub fn release_bound_at(&mut self, binding: RecordingBinding, held: Option<Duration>) -> Released {
        if self.active_binding != Some(binding) {
            return Released::Idle;
        }
        self.active_binding = None;
        self.release_inner(held)
    }

    fn release_inner(&mut self, held: Option<Duration>) -> Released {
        if !std::mem::take(&mut self.recording) {
            return Released::Idle;
        }
        // Aufnahmegebundenes finishing sofort beim Loslassen setzen, bevor der Pump noch Blöcke nachliefert.
        if let Some(f) = self.early_finish.as_ref() {
            f.store(true, Ordering::SeqCst);
        }
        let Some((mut recorder, warning)) = self.capture.stop() else {
            // Der Aufnahme-Thread ist weg; was er geschrieben hat, holt `recover()` beim nächsten Start.
            self.early = None;
            return Released::Failed("Das Mikrofon hat nicht mehr geantwortet. Die Aufnahme ist gesichert und wird beim nächsten Start gerettet.".into());
        };
        let pre_roll = std::mem::take(&mut self.pre_roll);
        let fresh = recorder.samples().saturating_sub(pre_roll);
        let spoken = fresh as f64 / SAMPLE_RATE as f64;
        let physical_tap = held.is_some_and(|h| h < Duration::from_secs_f64(MIN_SECONDS));
        // Physische Haltedauer und echt empfangene neue Samples getrennt auswerten:
        // - kurzer Tipp (physisch < 0,3 s) wird still verworfen,
        // - gehalten, aber null frische Samples: klare Leer-Meldung, nie alten Vorpuffer als Teilaufnahme zustellen,
        //   nie fälschlich Wiederherstellung versprechen.
        if fresh == 0 {
            self.early = None;
            recorder.discard();
            self.capture.discard_warm();
            if (physical_tap || held.is_none()) && warning.is_none() {
                return Released::TooShort;
            }
            if let Some(w) = warning {
                return Released::Failed(format!("{NO_AUDIO_NOTICE} ({w})"));
            }
            return Released::NoAudio;
        }
        if physical_tap && warning.is_none() {
            self.early = None;
            recorder.discard();
            self.capture.discard_warm();
            return Released::TooShort;
        }
        if held.is_none() && spoken < MIN_SECONDS && warning.is_none() {
            // Ohne Hook-Dauer (alte Aufrufer/Tests) bleibt die bisherige Regel: nur echte Kurztipps (frische Samples) verwerfen.
            self.early = None;
            recorder.discard();
            self.capture.discard_warm();
            return Released::TooShort;
        }
        // Ein Abbruch mitten in der Aufnahme (Mikrofon getrennt, Schreibfehler) ist eine Teilaufnahme: klar kennzeichnen,
        // damit die Zustellung sie nicht blind als vollständigen Text einfügt.
        if warning.is_some() {
            recorder.mark_partial();
        }
        match (recorder.finish(), warning) {
            (Ok(rec), None) => Released::Ready(rec),
            (Ok(rec), Some(w)) => Released::ReadyWithWarning(rec, w),
            (Err(e), _) => {
                self.early = None;
                Released::Failed(format!("Aufnahme ließ sich nicht abschließen ({e}). Sie wird beim nächsten Start gerettet."))
            }
        }
    }

    /// Die Diktat-Taste war Teil einer Tastenkombination (AltGr+Q für „@“): Aufnahme beenden und verwerfen, egal wie lang
    /// die Tasten gehalten wurden. Der Hook meldet das nur in den ersten Sekunden nach dem Drücken.
    pub fn cancel(&mut self) {
        self.active_binding = None;
        if let Some(rec) = self.stop_cancelled() { rec.discard(); }
    }

    /// Nur der Abbruch genau dieser Bindung verwirft die Aufnahme; ein verspätetes älteres Cancel wird ignoriert.
    pub fn cancel_bound(&mut self, binding: RecordingBinding) {
        if self.active_binding != Some(binding) {
            return;
        }
        self.cancel();
    }

    /// Erst nach der Bestätigung im Hook. Kein Einfügen und keine automatische Erkennung.
    pub fn escape_bound(&mut self, binding: RecordingBinding, protected: bool) -> Result<Option<Recording>, String> {
        if self.active_binding != Some(binding) {
            return Ok(None);
        }
        self.active_binding = None;
        let rec = self.stop_cancelled().ok_or_else(|| "Mikrofon antwortet nicht mehr".to_string())?;
        if protected {
            rec.discard();
            return Ok(None);
        }
        rec.abort().map_err(|e| e.to_string())
    }

    fn stop_cancelled(&mut self) -> Option<SafeRecorder> {
        if !std::mem::take(&mut self.recording) {
            return None;
        }
        if let Some(f) = self.early_finish.as_ref() {
            f.store(true, Ordering::SeqCst);
        }
        (self.pre_roll, self.early, self.early_finish) = (0, None, None);
        let (mut recorder, warning) = self.capture.cancel_capture()?;
        if warning.is_some() {
            recorder.mark_partial();
        }
        Some(recorder)
    }
}

type FileStamp = Option<(Option<SystemTime>, u64)>;

fn file_stamp(path: &Path) -> FileStamp {
    let meta = std::fs::metadata(path).ok()?;
    Some((meta.modified().ok(), meta.len()))
}

struct CachedResources {
    glossary_stamp: FileStamp,
    snippets_stamp: FileStamp,
    config_stamp: FileStamp,
    shell_stamp: FileStamp,
    glossary: GlossaryData,
    snippets: Vec<Snippet>,
    style: PostprocessStyle,
}

fn resource_cache() -> &'static Mutex<HashMap<PathBuf, Arc<CachedResources>>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Arc<CachedResources>>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Stil aus `config.json` (kanonisch mit CLI), mit Rückfall auf ältere Einträge in `windows-shell.json`
pub fn active_style(home: &Path) -> PostprocessStyle {
    let paths = Paths::new(home);
    let cfg = Config::load(&paths.config());
    if let Ok(entry) = cfg.get("style") {
        if !entry.is_default {
            if let Some(s) = entry.value.as_str() {
                return PostprocessStyle::parse(s);
            }
        }
    }
    if let Ok(bytes) = std::fs::read(crate::theme::shell_path(home)) {
        if let Ok(val) = serde_json::from_slice::<serde_json::Value>(&bytes) {
            if let Some(s) = val["style"].as_str() {
                return PostprocessStyle::parse(s);
            }
        }
    }
    PostprocessStyle::Auto
}

fn load_cached_resources(home: &Path) -> Arc<CachedResources> {
    let paths = Paths::new(home);
    let glossary_path = paths.glossary();
    let snippets_path = home.join("data").join("snippets.json");
    let config_path = paths.config();
    let shell_path = crate::theme::shell_path(home);

    let stamps = (
        file_stamp(&glossary_path),
        file_stamp(&snippets_path),
        file_stamp(&config_path),
        file_stamp(&shell_path),
    );
    if let Ok(cache) = resource_cache().lock() {
        if let Some(entry) = cache.get(home) {
            if (entry.glossary_stamp, entry.snippets_stamp, entry.config_stamp, entry.shell_stamp) == stamps {
                return Arc::clone(entry);
            }
        }
    }

    let glossary = GlossaryStore::at_home(home).load();
    let snippets = SnippetStore::at_home(home).active();
    let style = active_style(home);
    let entry = Arc::new(CachedResources {
        glossary_stamp: stamps.0,
        snippets_stamp: stamps.1,
        config_stamp: stamps.2,
        shell_stamp: stamps.3,
        glossary,
        snippets,
        style,
    });
    if let Ok(mut cache) = resource_cache().lock() {
        // Begrenzt auf 32 Homes (in Tests kommen viele Tempdirs vor)
        if cache.len() >= 32 && !cache.contains_key(home) {
            cache.clear();
        }
        cache.insert(home.to_path_buf(), Arc::clone(&entry));
    }
    entry
}

/// Was Tell über das Ziel eines Diktats weiß: wirksame Nachbearbeitung (Diktierprofil), Bildschirm-Begriffe, Inkognito
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DictationContext {
    /// `None` = nur der Stil aus den Einstellungen (ohne Profil, Selbstkorrektur und Form)
    pub options: Option<FinishOptions>,
    /// Begriffe aus dem aktiven Fenster (UI Automation), nie aus Passwortfeldern oder ausgeschlossenen Apps
    pub screen_terms: Vec<String>,
    /// Inkognito: kein Verlauf, keine Webhooks, kein Lernen
    pub incognito: bool,
    /// Name des greifenden Diktierprofils (`None` = Standardprofil)
    pub profile: Option<String>,
}

impl DictationContext {
    /// Profil, Form und Inkognito für die Ziel-App aus den Einstellungen
    pub fn for_app(home: &Path, exe: Option<&str>, screen_terms: Vec<String>) -> Self {
        let cfg = Config::load(&Paths::new(home).config());
        let resolved = tell_core::config::profiles::resolve(home, &cfg, exe);
        let mut options = resolved.options;
        if resolved.profile.is_none() {
            options.style = active_style(home);
        }
        Self { options: Some(options), screen_terms, incognito: cfg.bool("incognito"), profile: resolved.profile }
    }
}

/// Nachbearbeitung mit Kontext: unveränderlicher Arc-Snapshot von Glossar und Snippets, dazu Profil und Bildschirm-Begriffe
pub fn finish_with_context(home: &Path, raw: &str, ctx: &DictationContext) -> pipeline::Finished {
    let res = load_cached_resources(home);
    let values = PlaceholderValues::now();
    let fill = |t: &str| snippets::fill_placeholders(t, &values);
    let opts = ctx.options.clone().unwrap_or_else(|| FinishOptions { style: res.style, ..FinishOptions::default() });
    pipeline::finish_with(raw, &res.glossary, &res.snippets, &ctx.screen_terms, &fill, &opts)
}

/// Nachbearbeitung wie im Kern-CLI: unveränderlicher Arc-Snapshot von Glossar, Snippets und Stil (`auto` / `light` / `raw`)
pub fn finish_text(home: &Path, raw: &str) -> String {
    finish_with_context(home, raw, &DictationContext::default()).text
}

/// Was nach einer Zustellung in der Pille steht (`None` = Text ist normal angekommen)
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Report {
    pub text: Option<String>,
    pub notice: Option<String>,
    /// Liegt der Text nach der Zustellung in der Zwischenablage?
    pub on_clipboard: bool,
    /// Kam der Text nicht im Feld an, steht er mit dieser Ursache auf der Rettungskarte
    pub rescue: Option<RescueCause>,
    /// Text vor der Snippet-Ersetzung (für „Wörtlich“ im Verlauf)
    pub literal: Option<String>,
}

/// Hinweis bei einer unvollständigen Teilaufnahme: Text landet im Verlauf (und nach Möglichkeit in der Zwischenablage), wird
/// aber nicht blind in ein Fenster getippt; die Aufnahme bleibt als Teilaufnahme gesichert.
pub fn partial_notice(on_clipboard: bool) -> &'static str {
    if on_clipboard {
        "Teilaufnahme unvollständig, wiederherstellbar – kopiert"
    } else {
        "Teilaufnahme unvollständig, wiederherstellbar – im Verlauf"
    }
}

/// Fehler eines Erkennungs-/Zustelllaufs in die Pille übersetzen; die Aufnahme bleibt gesichert. Ausnahme: nicht verstanden
/// im Inkognito-Modus. Dann gäbe es nur Audio und Text, die niemand mehr sehen soll: Beides verschwindet.
fn report_failure(dir: &Path, rec: &Recording, result: DeliverError, outcome: Option<Outcome>, incognito: bool) -> Report {
    match result {
        DeliverError::Inject { text, .. } => {
            Report { text: Some(text), notice: Some(NOTICE_HISTORY_ONLY.into()), rescue: Some(RescueCause::NotDelivered), ..Report::default() }
        }
        DeliverError::NothingRecognized { .. } => failed("Nichts erkannt. Die Aufnahme bleibt im Verlauf.".into()),
        DeliverError::NotUnderstood { .. } if incognito => {
            forget_recording(dir, &rec.id);
            failed("Nicht verstanden. Inkognito sichert keine Aufnahme, bitte diktiere noch einmal.".into())
        }
        DeliverError::NotUnderstood { .. } => failed("Nicht verstanden. Die Aufnahme bleibt im Verlauf.".into()),
        DeliverError::Asr { source: AsrError::Hung(_), .. } => failed("Erkennung hing – Aufnahme gesichert".into()),
        DeliverError::Asr { source: AsrError::Incomplete { text, .. }, .. } => {
            let has_text = !text.trim().is_empty();
            if has_text {
                let _ = tell_core::fsutil::write_atomic(&rec.text_path(), text.as_bytes());
            }
            Report {
                text: has_text.then_some(text),
                notice: Some("Erkennung unvollständig – Teiltext gesichert".into()),
                rescue: has_text.then_some(RescueCause::Partial),
                ..Report::default()
            }
        }
        DeliverError::Asr { .. } => failed("Erkennung fehlgeschlagen. Die Aufnahme ist gesichert.".into()),
        DeliverError::Stuck { .. } => failed("Erkennung hing, Platte voll – Aufnahme gesichert".into()),
        // Nach erfolgreichem Einfügen kann nur noch `mark_done()` scheitern: das ist kein Diktatfehler, der Text steht
        // bereits in der App (und im Verlauf); nur das Aufräumen der WAV-Datei wird getrennt gemeldet.
        DeliverError::Io(_) if outcome.is_some() => {
            let outcome = outcome.unwrap();
            let text = std::fs::read_to_string(rec.text_path()).ok().filter(|t| !t.trim().is_empty());
            Report {
                text,
                notice: Some("Eingefügt; ließ sich nicht als zugestellt markieren".into()),
                on_clipboard: outcome.on_clipboard(),
                ..Report::default()
            }
        }
        DeliverError::Io(_) | DeliverError::Persist { .. } => failed("Das Diktat ist fehlgeschlagen. Die Aufnahme ist gesichert.".into()),
    }
}

/// Erkennen, nachbearbeiten, speichern, einfügen. Jeder Ausgang lässt Audio und, sobald vorhanden, Text im Verlauf.
/// Ein späterer Wechsel ins Passwortfeld löscht eine ursprünglich zulässige Aufnahme nie: `SafeInjector` prüft den
/// aktuellen Feldkontext unmittelbar vor der Eingabe und speichert den Text nur lokal (weder Tastatur noch Zwischenablage).
pub fn deliver<O: InsertOs>(store: &RecordingStore, home: &Path, rec: &Recording, asr: &dyn AsrEngine, injector: &SafeInjector<O>, target: Target) -> Report {
    deliver_with(store, home, rec, asr, injector, target, &DictationContext::default())
}

/// Wie `deliver`, mit Diktierprofil, Bildschirm-Begriffen und Inkognito. Inkognito: Sobald der Text feststeht, verschwinden
/// Text, Metadaten und Audio dieser Aufnahme, ebenso bei fremder Schrift („nicht verstanden“); der Rohtext kommt gar nicht erst
/// auf die Platte. Wurde nichts erkannt, bleibt nur das Audio zum Nachholen. Inkognito-Text kommt nie auf die Rettungskarte, und Webhooks bekommen inkognito nie etwas.
#[allow(clippy::too_many_arguments)]
pub fn deliver_with<O: InsertOs>(
    store: &RecordingStore,
    home: &Path,
    rec: &Recording,
    asr: &dyn AsrEngine,
    injector: &SafeInjector<O>,
    target: Target,
    ctx: &DictationContext,
) -> Report {
    let literal = Mutex::new(None);
    let post = |raw: &str| {
        let f = finish_with_context(home, raw, ctx);
        *literal.lock().unwrap_or_else(|e| e.into_inner()) = f.literal;
        f.text
    };
    let mut report = deliver_inner(store, home, rec, asr, injector, target, &post, ctx.incognito);
    report.literal = literal.into_inner().unwrap_or_else(|e| e.into_inner()).filter(|_| report.text.is_some());
    if ctx.incognito {
        // Nichts von einem Inkognito-Diktat bleibt greifbar: keine Rettungskarte, kein „Wörtlich“
        report.rescue = None;
        report.literal = None;
        if report.text.is_some() {
            forget_recording(store.dir(), &rec.id);
        }
    }
    report
}

/// Rettungskarte nach einer Zustellung anbieten (wie `win/mod.rs`, Job::Deliver). Nie für Inkognito-Diktate, nie ohne
/// Ursache oder ohne Text. `true`, wenn die Karte jetzt steht.
pub fn offer_rescue(rescue: &crate::rescue::RescueStore, report: &Report, id: &str, target: Target, incognito: bool) -> bool {
    if incognito {
        return false;
    }
    let (Some(cause), Some(text)) = (report.rescue, &report.text) else { return false };
    if text.trim().is_empty() {
        return false;
    }
    rescue.offer(crate::rescue::Rescue {
        id: id.to_string(),
        text: text.clone(),
        cause,
        at_ms: crate::rescue::now_ms(),
        target: if let Target::Window(w) = target { Some(w) } else { None },
    });
    true
}

thread_local! {
    static CREATED_EVENTS: std::cell::RefCell<Option<Vec<String>>> = const { std::cell::RefCell::new(None) };
}

/// Für Tests: führt `f` aus und liefert dazu die IDs, für die dieser Thread `dictation.created` ausgelöst hat
pub fn observe_dictation_created<R>(f: impl FnOnce() -> R) -> (R, Vec<String>) {
    CREATED_EVENTS.with(|c| *c.borrow_mut() = Some(Vec::new()));
    let r = f();
    let ids = CREATED_EVENTS.with(|c| c.borrow_mut().take()).unwrap_or_default();
    (r, ids)
}

/// Darf ein Diktat den Webhook `dictation.created` auslösen? Nie inkognito, nie wenn der Text in einem Passwortfeld landen
/// sollte (spät erkanntes Passwortfeld: der Text liegt nur lokal).
pub fn webhook_allowed(incognito: bool, outcome: Option<Outcome>) -> bool {
    !incognito && outcome != Some(Outcome::PasswordField)
}

/// Alle Dateien einer Aufnahme löschen (Inkognito)
pub fn forget_recording(dir: &Path, id: &str) {
    for suffix in [".txt", ".raw.txt", ".meta.json", ".done.wav", ".wav", ".quarantine"] {
        let _ = std::fs::remove_file(dir.join(format!("{id}{suffix}")));
    }
}

/// Aufnahmen, an denen gerade gearbeitet wird: laufende und eingereihte Diktate, beim Nachholen die aktuelle
pub type LiveIds = Arc<Mutex<HashSet<String>>>;

/// Belegt eine Aufnahme beim Nachholen, bis der Wert fällt (auch bei einem Panic)
pub struct Claim {
    live: LiveIds,
    id: String,
}

impl Claim {
    /// `None`: an der Aufnahme arbeitet schon jemand
    pub fn take(live: &LiveIds, id: &str) -> Option<Self> {
        let free = live.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_string());
        free.then(|| Self { live: live.clone(), id: id.to_string() })
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        self.live.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.id);
    }
}

/// `delete` nur ausführen, wenn niemand an der Aufnahme arbeitet; solange es läuft, fängt auch niemand damit an
pub fn delete_unless_live(live: &LiveIds, id: &str, delete: &dyn Fn() -> Result<(), RpcError>) -> Result<(), RpcError> {
    let live = live.lock().unwrap_or_else(|e| e.into_inner());
    if live.contains(id) { Err(RpcError::still_converting()) } else { delete() }
}

/// Zähler offener Diktate nach einem Lauf: Eine Aufnahme zählt nur, solange ihr Audio wartet (`.wav`, zurückgestellt
/// `.hang.wav`). Zugestellt (`.done.wav`), inkognito vergessen oder gelöscht zählt sie nicht mehr.
pub fn settle_pending(open: &mut HashSet<String>, dir: &Path, id: &str) {
    if ![".wav", ".hang.wav"].iter().any(|suffix| dir.join(format!("{id}{suffix}")).exists()) {
        open.remove(id);
    }
}

#[allow(clippy::too_many_arguments)]
fn deliver_inner<O: InsertOs>(
    store: &RecordingStore,
    home: &Path,
    rec: &Recording,
    asr: &dyn AsrEngine,
    injector: &SafeInjector<O>,
    target: Target,
    post: &dyn Fn(&str) -> String,
    incognito: bool,
) -> Report {
    let partial = rec.partial();
    let raw_text = if incognito { RawText::Never } else { RawText::Keep };
    // Erst nach dem Einfügen entscheiden: der Ausgang sagt, ob das Ziel ein Passwortfeld war
    let created = |id: &str, text: &str, outcome: Option<Outcome>| {
        if webhook_allowed(incognito, outcome) {
            CREATED_EVENTS.with(|c| {
                if let Some(ids) = c.borrow_mut().as_mut() {
                    ids.push(id.to_string());
                }
            });
            tell_core::webhooks::dictation_created(home, store.dir(), id, text);
        }
    };
    // Teilaufnahmen nie blind in das gerade fokussierte Fenster tippen: Text nur sichern (Verlauf + Zwischenablage,
    // beim manuellen Nachholen ganz ohne Zwischenablage).
    injector.arm(if partial {
        if target == Target::StoreOnlyNoClipboard {
            Target::StoreOnlyNoClipboard
        } else {
            Target::StoreOnly
        }
    } else {
        target
    });
    if partial {
        // Teilaufnahmen bleiben als offene `.wav` erhalten (nicht vorzeitig als `.done` wegräumbar).
        let text = match store.transcribe_only_as(rec, asr, post, raw_text) {
            Ok(text) => text,
            Err(e) => return report_failure(store.dir(), rec, e, injector.take_outcome(), incognito),
        };
        if let Err(e) = injector.insert(&text) {
            let outcome = injector.take_outcome();
            created(&rec.id, &text, outcome);
            return report_failure(store.dir(), rec, DeliverError::Inject { wav: rec.wav.clone(), txt: rec.text_path(), text, source: e }, None, incognito);
        }
        let outcome = injector.take_outcome();
        created(&rec.id, &text, outcome);
        let on_clipboard = outcome.is_some_and(Outcome::on_clipboard);
        let rescue = (outcome != Some(Outcome::PasswordField)).then_some(RescueCause::Partial);
        return Report { text: Some(text), notice: Some(partial_notice(on_clipboard).to_string()), on_clipboard, rescue, literal: None };
    }
    let result = store.deliver_as(rec, asr, post, injector, raw_text);
    let outcome = injector.take_outcome();
    match &result {
        Ok(d) => created(&d.id, &d.text, outcome),
        Err(DeliverError::Inject { text, .. }) => created(&rec.id, text, outcome),
        Err(DeliverError::Asr { source: AsrError::Incomplete { text, .. }, .. }) if !text.trim().is_empty() => created(&rec.id, text, outcome),
        Err(_) => {}
    }
    match result {
        Ok(d) => {
            let on_clipboard = outcome.is_some_and(Outcome::on_clipboard);
            Report {
                text: Some(d.text),
                notice: outcome.and_then(Outcome::notice).map(str::to_string),
                on_clipboard,
                rescue: outcome.and_then(RescueCause::from_outcome),
                literal: None,
            }
        }
        Err(e) => report_failure(store.dir(), rec, e, outcome, incognito),
    }
}

/// Zustellen mit Vorab-Erkennung und Zeitgrenze: erkennt nur, was `early` noch nicht hat, unter `gate` (wartet auf ein
/// laufendes Stück der Vorab-Erkennung, danach kommt sie nicht mehr dazwischen). Hängt ein Stück länger als `patience` plus
/// doppelte Stücklänge, oder hing schon die Vorab-Erkennung, endet die Zustellung sofort: die Aufnahme bleibt gesichert und
/// offen (in Quarantäne, kein automatischer neuer Versuch), nichts wird eingefügt, und der zweite Wert `true` sagt, dass die
/// Engine ersetzt gehört.
#[allow(clippy::too_many_arguments)]
pub fn deliver_guarded<O: InsertOs>(
    store: &RecordingStore,
    home: &Path,
    rec: &Recording,
    engine: SharedEngine,
    early: Option<JoinHandle<Early>>,
    patience: Duration,
    gate: &DecodeGate,
    injector: &SafeInjector<O>,
    target: Target,
) -> (Report, bool) {
    deliver_guarded_with(store, home, rec, engine, early, patience, gate, injector, target, &DictationContext::default())
}

/// `deliver_guarded` mit Diktierprofil, Bildschirm-Begriffen und Inkognito
#[allow(clippy::too_many_arguments)]
pub fn deliver_guarded_with<O: InsertOs>(
    store: &RecordingStore,
    home: &Path,
    rec: &Recording,
    engine: SharedEngine,
    early: Option<JoinHandle<Early>>,
    patience: Duration,
    gate: &DecodeGate,
    injector: &SafeInjector<O>,
    target: Target,
    ctx: &DictationContext,
) -> (Report, bool) {
    let early = early.and_then(|h| h.join().ok());
    let early_hung = early.as_ref().is_some_and(Early::hung);
    let dog = Arc::new(Watchdog::new(engine, patience));
    let rest = Continued::new(dog.clone(), early);
    let report = deliver_with(store, home, rec, &Gated::new(&rest, gate), injector, target, ctx);
    (report, early_hung || dog.hung())
}

fn failed(notice: String) -> Report {
    Report { notice: Some(notice), ..Report::default() }
}

// MARK: Auto-Lernen nach dem Einfügen

/// Ruhe, nach der eine Änderung im Feld als fertige Korrektur gilt
pub const LEARN_PAUSE_MS: u64 = 2_000;
/// Längste Beobachtung nach dem Einfügen
pub const LEARN_WINDOW_MS: u64 = 30_000;

/// Beobachtet das Zielfeld nach dem Einfügen (UI-Automation-Text, nie in Passwortfeldern): Ändert der Nutzer das Diktat und
/// macht eine Pause, kommt die korrigierte Fassung heraus. Jeder unlesbare Blick (Fokus weg, Passwortfeld, ausgeschlossene
/// App) beendet die Beobachtung ohne Lernen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LearnWatch {
    inserted: String,
    baseline: Option<String>,
    last: String,
    last_change_ms: u64,
    started_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WatchStep {
    /// Weiter beobachten
    Watch,
    /// Fertig: korrigierte Fassung des Diktats, wenn es eine echte Korrektur gab
    Done(Option<String>),
}

impl LearnWatch {
    pub fn new(inserted: &str, now_ms: u64) -> Self {
        Self { inserted: inserted.trim().to_string(), baseline: None, last: String::new(), last_change_ms: now_ms, started_ms: now_ms }
    }

    pub fn observe(&mut self, field: Option<&str>, now_ms: u64) -> WatchStep {
        let Some(text) = field else { return WatchStep::Done(None) };
        let Some(baseline) = self.baseline.clone() else {
            if self.inserted.is_empty() || !text.contains(&self.inserted) {
                return WatchStep::Done(None);
            }
            self.baseline = Some(text.to_string());
            self.last = text.to_string();
            self.last_change_ms = now_ms;
            return WatchStep::Watch;
        };
        if text != self.last {
            self.last = text.to_string();
            self.last_change_ms = now_ms;
        }
        let settled = self.last != baseline && now_ms.saturating_sub(self.last_change_ms) >= LEARN_PAUSE_MS;
        if settled || now_ms.saturating_sub(self.started_ms) >= LEARN_WINDOW_MS {
            return WatchStep::Done(tell_core::learning::edited_dictation(&baseline, &self.inserted, &self.last));
        }
        WatchStep::Watch
    }
}

// MARK: Passwortschutz (fail-closed)

/// Fokussiertes Feld laut UI Automation
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct UiaField {
    pub is_password: bool,
    /// Steuerelementtyp Edit/Document (Eingabefeld)
    pub is_edit: bool,
    pub name: String,
    pub automation_id: String,
    pub class_name: String,
}

/// Antwort der UIA-Abfrage zum Fokus
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UiaProbe {
    /// Noch nicht gefragt (schnelle Vorprüfung im Hotkey-Thread, die UIA-Antwort kommt nach)
    NotAsked,
    /// Abfrage gescheitert oder Zeitlimit: zählt als gesperrt
    Failed,
    Field(UiaField),
}

/// Alles, was über Diktieren in das aktuelle Feld entscheidet
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldProbe {
    /// `Some(true)`: Sicherer Desktop (UAC, Anmeldung) aktiv; `None`: nicht feststellbar
    pub secure_desktop: Option<bool>,
    /// Ziel-App steht unter „Ausgeschlossene Apps“
    pub excluded: bool,
    /// Win32: `ES_PASSWORD` oder `EM_GETPASSWORDCHAR`
    pub win32_password: bool,
    pub uia: UiaProbe,
}

/// Warum nicht diktiert wird
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lock {
    SecureDesktop,
    Excluded,
    PasswordField,
    /// Abfrage gescheitert oder Feld sieht nach Geheimnis aus: lieber sperren
    Unverifiable,
}

impl Lock {
    pub fn notice(self) -> &'static str {
        match self {
            Lock::SecureDesktop => "Sicherer Desktop – kein Diktat",
            Lock::Excluded => "Ausgeschlossene App – kein Diktat",
            Lock::PasswordField => "Passwortfeld – Diktat gesperrt",
            Lock::Unverifiable => "Feld nicht prüfbar – Diktat gesperrt",
        }
    }
}

const SECRET_HINTS: [&str; 10] = ["passw", "kennwort", "passwort", "passcode", "pin", "geheim", "secret", "otp", "2fa", "tan"];

/// Eingabefeld, dessen Name oder Kennung nach Geheimnis klingt (Felder, die `IsPassword` nicht setzen)
pub fn looks_like_secret(f: &UiaField) -> bool {
    if !f.is_edit {
        return false;
    }
    let words = |s: &str| -> Vec<String> {
        s.to_lowercase().split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(str::to_string).collect()
    };
    [&f.name, &f.automation_id, &f.class_name].iter().flat_map(|s| words(s)).any(|w| {
        SECRET_HINTS.iter().any(|h| if h.len() <= 3 { w == *h } else { w.contains(h) })
    })
}

/// Fail-closed: jede Unklarheit sperrt. Reihenfolge = was der Nutzer als Grund sieht.
pub fn secure_lock(p: &FieldProbe) -> Option<Lock> {
    match p.secure_desktop {
        Some(true) => return Some(Lock::SecureDesktop),
        None => return Some(Lock::Unverifiable),
        Some(false) => {}
    }
    if p.excluded {
        return Some(Lock::Excluded);
    }
    if p.win32_password {
        return Some(Lock::PasswordField);
    }
    match &p.uia {
        UiaProbe::NotAsked => None,
        UiaProbe::Failed => Some(Lock::Unverifiable),
        UiaProbe::Field(f) if f.is_password => Some(Lock::PasswordField),
        UiaProbe::Field(f) if looks_like_secret(f) => Some(Lock::Unverifiable),
        UiaProbe::Field(_) => None,
    }
}

fn last_learned_path(home: &Path) -> PathBuf {
    home.join("data").join("last-learned.json")
}

/// Ein Lern-Vorgang; so steht der letzte auch in `last-learned.json`
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct LearnEvent {
    /// Kennung für genau dieses „Rückgängig“ (`learned-undo:<nonce>`); `None`: nichts gemerkt, nicht rücknehmbar
    pub id: Option<String>,
    pub pairs: Vec<Learned>,
}

impl LearnEvent {
    /// Pillen-Handlung zu „Gelernt: X → Y“: nimmt genau diesen Vorgang zurück
    pub fn undo_action(&self) -> Option<crate::shell::PillAction> {
        self.id.clone().map(|id| crate::shell::PillAction { id, label: "Rückgängig".into() })
    }
}

const UNDO_LEARNED_ACTION: &str = "learned-undo";

/// Eindeutig auch über Neustarts: Startzeit des Vorgangs plus Zähler
fn new_undo_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    format!("{UNDO_LEARNED_ACTION}:{nanos:x}-{:x}", NEXT.fetch_add(1, Ordering::Relaxed))
}

pub fn is_undo_learned_action(id: &str) -> bool {
    id.strip_prefix(UNDO_LEARNED_ACTION).is_some_and(|rest| rest.starts_with(':'))
}

/// Lernen und Zurücknehmen laufen in verschiedenen Threads: Glossar und `last-learned.json` ändern sich nur zusammen
static LAST_LEARNED: Mutex<()> = Mutex::new(());

/// Aus einer Korrektur lernen (nur mit `auto-learn`, nie inkognito) und für „Rückgängig“ merken
pub fn learn_from_correction(home: &Path, raw: &str, polished: &str, corrected: &str) -> LearnEvent {
    let cfg = Config::load(&Paths::new(home).config());
    if cfg.bool("incognito") {
        return LearnEvent::default();
    }
    let _guard = LAST_LEARNED.lock().unwrap_or_else(|e| e.into_inner());
    let g = GlossaryStore::at_home(home);
    if !cfg.bool("auto-learn") {
        return LearnEvent { id: None, pairs: g.record_correction(raw, polished, corrected) };
    }
    let pairs = g.learn_correction(raw, polished, corrected, true);
    if pairs.is_empty() {
        return LearnEvent::default();
    }
    let event = LearnEvent { id: Some(new_undo_id()), pairs };
    let saved = serde_json::to_vec(&event).is_ok_and(|bytes| tell_core::fsutil::write_atomic(&last_learned_path(home), &bytes).is_ok());
    if saved { event } else { LearnEvent { id: None, ..event } }
}

/// Gemerkter Lern-Vorgang; Tell bis 0.5 schrieb nur die Liste der Paare, ohne Kennung
fn read_last_learned(home: &Path) -> LearnEvent {
    let Ok(bytes) = std::fs::read(last_learned_path(home)) else { return LearnEvent::default() };
    serde_json::from_slice(&bytes)
        .or_else(|_| serde_json::from_slice(&bytes).map(|pairs| LearnEvent { id: None, pairs }))
        .unwrap_or_default()
}

/// „Rückgängig“ für das zuletzt Gelernte; liefert, was zurückgenommen wurde
pub fn undo_last_learned(home: &Path) -> Vec<Learned> {
    undo_learned_where(home, |_| true)
}

/// „Rückgängig“ für genau den Lern-Vorgang `id`. Hat Tell inzwischen etwas Neueres gelernt, bleibt alles stehen.
pub fn undo_last_learned_if(home: &Path, id: &str) -> Vec<Learned> {
    undo_learned_where(home, |last| last.id.as_deref() == Some(id))
}

fn undo_learned_where(home: &Path, wanted: impl FnOnce(&LearnEvent) -> bool) -> Vec<Learned> {
    let _guard = LAST_LEARNED.lock().unwrap_or_else(|e| e.into_inner());
    let last = read_last_learned(home);
    if !wanted(&last) {
        return Vec::new();
    }
    GlossaryStore::at_home(home).unlearn(&last.pairs);
    let _ = std::fs::remove_file(last_learned_path(home));
    last.pairs
}

/// „Gelernt: X → Y“ (mit „+n“ bei mehreren Paaren)
pub fn learned_label(learned: &[Learned]) -> Option<String> {
    let first = learned.first()?;
    let more = if learned.len() > 1 { format!(" +{}", learned.len() - 1) } else { String::new() };
    Some(format!("Gelernt: {} → {}{more}", first.heard, first.canonical))
}

// MARK: Datei-Transkription

/// Plausible Abtastraten einer Audiodatei; alles andere ist kaputt oder präpariert
pub const PLAUSIBLE_RATES: std::ops::RangeInclusive<u32> = 1_000..=384_000;
/// Höchstens so viele Kanäle je Datei
pub const MAX_CHANNELS: u16 = 32;

/// Beliebiges 16-Bit-PCM auf 16 kHz mono bringen (Mittelwert der Kanäle, lineare Interpolation), höchstens `max_samples`
/// Samples. Die Ausgabelänge wird vor jeder Allokation begrenzt: eine präparierte Abtastrate (etwa 1 Hz) kann den Speicher
/// nie sprengen. Unplausible Raten oder Kanalzahlen sind ein Fehler.
pub fn to_mono_16k(samples: &[i16], rate: u32, channels: u16, max_samples: usize) -> Result<Vec<i16>, String> {
    if !PLAUSIBLE_RATES.contains(&rate) {
        return Err(format!("Unplausible Abtastrate ({rate} Hz)"));
    }
    if channels == 0 || channels > MAX_CHANNELS {
        return Err(format!("Unplausible Kanalzahl ({channels})"));
    }
    let ch = channels as usize;
    let frames = samples.len().div_ceil(ch);
    let frame = |j: usize| -> f32 {
        let f = &samples[j * ch..((j + 1) * ch).min(samples.len())];
        f.iter().map(|s| *s as f32).sum::<f32>() / f.len() as f32
    };
    if frames == 0 {
        return Ok(Vec::new());
    }
    if rate == SAMPLE_RATE {
        return Ok((0..frames.min(max_samples)).map(|j| frame(j).round() as i16).collect());
    }
    // Ausgabelänge in u128 rechnen und begrenzen, bevor etwas angelegt wird
    let wanted = (frames as u128 * SAMPLE_RATE as u128 / rate as u128).max(1);
    let n = usize::try_from(wanted.min(max_samples as u128)).unwrap_or(max_samples);
    let step = rate as f64 / SAMPLE_RATE as f64;
    let mut out = Vec::new();
    out.try_reserve_exact(n).map_err(|_| "Zu wenig Speicher für die Datei".to_string())?;
    out.extend((0..n).map(|i| {
        let pos = i as f64 * step;
        let j = pos.floor() as usize;
        let frac = (pos - j as f64) as f32;
        let a = frame(j.min(frames - 1));
        let b = frame((j + 1).min(frames - 1));
        (a + (b - a) * frac).round().clamp(i16::MIN as f32, i16::MAX as f32) as i16
    }));
    Ok(out)
}

/// WAV und Media Foundation liefern häufig schon das Zielformat.
pub fn into_mono_16k(mut samples: Vec<i16>, rate: u32, channels: u16, max_samples: usize) -> Result<Vec<i16>, String> {
    if rate == SAMPLE_RATE && channels == 1 {
        samples.truncate(max_samples);
        return Ok(samples);
    }
    to_mono_16k(&samples, rate, channels, max_samples)
}

/// Größte WAV-Datei, die die Datei-Transkription liest (über dem Upload-Limit, unter jedem Speicherproblem)
pub const MAX_WAV_BYTES: u64 = 512 * 1024 * 1024;

/// WAV-Datei für die Datei-Transkription lesen: zuerst nur den Kopf (`read_info`), Format, Rate, Kanäle und Dateigröße
/// prüfen, erst dann die Samples. `Ok(None)` = keine WAV-Datei (dann übernimmt Media Foundation).
pub fn decode_wav(path: &Path) -> Result<Option<Vec<i16>>, String> {
    let Some(info) = tell_core::wav::read_info(path).map_err(|e| format!("Datei nicht lesbar ({e})"))? else {
        return Ok(None);
    };
    if info.bits != 16 {
        // Andere Bittiefen kann Media Foundation wandeln
        return Ok(None);
    }
    if !PLAUSIBLE_RATES.contains(&info.sample_rate) {
        return Err(format!("Unplausible Abtastrate ({} Hz)", info.sample_rate));
    }
    if info.channels == 0 || info.channels > MAX_CHANNELS {
        return Err(format!("Unplausible Kanalzahl ({})", info.channels));
    }
    let size = std::fs::metadata(path).map_err(|e| format!("Datei nicht lesbar ({e})"))?.len();
    if size > MAX_WAV_BYTES {
        return Err("WAV-Datei zu groß".into());
    }
    let pcm = tell_core::wav::read_pcm16(path).map_err(|e| format!("Datei nicht lesbar ({e})"))?;
    into_mono_16k(pcm.samples, pcm.sample_rate, pcm.channels, MAX_FILE_SAMPLES).map(Some)
}

/// Temp-Datei, die beim Verlassen des Gültigkeitsbereichs gelöscht wird, auch bei Fehler oder Panic (`keep` gibt sie ab)
pub struct TempFile(Option<PathBuf>);

impl TempFile {
    pub fn new(path: PathBuf) -> Self {
        Self(Some(path))
    }
    pub fn path(&self) -> &Path {
        self.0.as_deref().unwrap_or(Path::new(""))
    }
    /// Datei bleibt liegen; ein anderer Besitzer räumt sie weg
    pub fn keep(mut self) {
        self.0 = None;
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        if let Some(p) = self.0.take() {
            let _ = std::fs::remove_file(p);
        }
    }
}

/// Ordner der hochgeladenen Dateien für die Datei-Transkription
pub fn imports_dir(home: &Path) -> PathBuf {
    home.join("cache").join("imports")
}

/// Beim Start: liegengebliebene Uploads (Absturz, Abbruch) wegräumen. Läuft, bevor ein Transkriptions-Job starten kann.
pub fn clean_imports(home: &Path) -> usize {
    let Ok(entries) = std::fs::read_dir(imports_dir(home)) else { return 0 };
    entries
        .flatten()
        .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
        .filter(|e| std::fs::remove_file(e.path()).is_ok())
        .count()
}

/// Längste Datei, die transkribiert wird (3 Stunden bei 16 kHz)
pub const MAX_FILE_SAMPLES: usize = 3 * 3600 * SAMPLE_RATE as usize;

/// Eine Audiodatei (16 kHz mono) als Aufnahme im Verlauf ablegen, erkennen und als erledigt markieren. Liefert (ID, Text).
pub fn transcribe_samples(store: &RecordingStore, home: &Path, samples: &[i16], asr: &dyn AsrEngine, source: &str) -> Result<(String, String), String> {
    if samples.len() < (MIN_SECONDS * SAMPLE_RATE as f64) as usize {
        return Err("Datei zu kurz".into());
    }
    if samples.len() > MAX_FILE_SAMPLES {
        return Err("Datei länger als 3 Stunden".into());
    }
    let mut recorder = store.start(SAMPLE_RATE).map_err(|e| e.to_string())?;
    for block in samples.chunks(SAMPLE_RATE as usize) {
        recorder.write_block(block).map_err(|e| e.to_string())?;
    }
    let rec = recorder.finish().map_err(|e| e.to_string())?;
    let post = |raw: &str| finish_text(home, raw);
    let text = store.transcribe_only(&rec, asr, &post).map_err(|e| e.to_string())?;
    store.mark_done(&rec).map_err(|e| e.to_string())?;
    let name = Path::new(source).file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    let meta = serde_json::json!({"app": "Datei", "source": name});
    let _ = tell_core::fsutil::write_atomic(&store.dir().join(format!("{}.meta.json", rec.id)), meta.to_string().as_bytes());
    Ok((rec.id, text))
}

pub fn startup_notice(key: &str, sessions: &[tell_core::recorder::PendingSession]) -> Option<String> {
    sessions.is_empty().then(|| format!("Tell läuft. {key} halten und sprechen."))
}

/// Meldung nach „Offene Diktate nachholen“. Von der Zwischenablage ist nur die Rede, wenn das neueste Diktat dort
/// wirklich angekommen ist.
pub fn catch_up_notice(done: usize, left: usize, newest_on_clipboard: bool) -> String {
    if done == 0 {
        return "Kein offenes Diktat ließ sich erkennen. Die Aufnahmen bleiben im Verlauf.".into();
    }
    let count = if done == 1 { "1 Diktat".to_string() } else { format!("{done} Diktate") };
    let open = if left == 0 { String::new() } else { format!(", {left} bleiben offen") };
    if newest_on_clipboard {
        format!("{count} nachgeholt{open}. Das neueste liegt in der Zwischenablage (Strg+V), alle stehen im Verlauf.")
    } else {
        format!("{count} nachgeholt und im Verlauf gespeichert{open}. Die Zwischenablage war nicht erreichbar (Infobereich → Letztes Diktat kopieren).")
    }
}

/// Neuester fertiger Text im Verlauf (`<id>.txt`, nicht die Rohfassung `<id>.raw.txt`)
pub fn latest_text(recordings: &Path) -> Option<String> {
    let mut names: Vec<_> = std::fs::read_dir(recordings)
        .ok()?
        .flatten()
        .map(|e| e.file_name().to_string_lossy().to_string())
        .filter(|n| n.starts_with("rec-") && n.ends_with(".txt") && !n.ends_with(".raw.txt"))
        .collect();
    names.sort();
    let text = std::fs::read_to_string(recordings.join(names.pop()?)).ok()?;
    (!text.trim().is_empty()).then_some(text)
}

/// Windows meldet Bluetooth-Mikrofone über den Geräte-Enumerator (`BTHENUM` klassisch, `BTHHFENUM` Freisprechprofil,
/// `BTHLEDEVICE` LE Audio). Solche Geräte wählt Tell nie von selbst (`avoid-bluetooth-mic`).
pub fn is_bluetooth_enumerator(name: &str) -> bool {
    name.trim().to_ascii_uppercase().starts_with("BTH")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wav_file(dir: &Path, rate: u32, channels: u16, samples: usize) -> PathBuf {
        let path = dir.join(format!("w-{rate}-{channels}-{samples}.wav"));
        let mut bytes = tell_core::wav::header((samples * 2) as u32, rate, channels).to_vec();
        bytes.extend((0..samples).flat_map(|i| (((i % 200) as i16 - 100) * 50).to_le_bytes()));
        std::fs::write(&path, bytes).unwrap();
        path
    }

    /// P0: Eine präparierte WAV mit 1 Hz hätte `frames × 16 000` Samples angelegt (40 000 Frames → 640 Mio. Samples).
    #[test]
    fn prepared_wav_with_sample_rate_1_is_refused_before_any_large_allocation() {
        let dir = tempfile::tempdir().unwrap();
        let bad = wav_file(dir.path(), 1, 1, 40_000);
        let r = decode_wav(&bad);
        assert!(r.as_ref().is_err_and(|e| e.contains("Abtastrate")), "{:?}", r.as_ref().map(|v| v.as_ref().map(Vec::len)));
        assert!(to_mono_16k(&[1, 2, 3], 1, 1, MAX_FILE_SAMPLES).is_err());
        assert!(to_mono_16k(&[1, 2, 3], 0, 1, MAX_FILE_SAMPLES).is_err());
        assert!(to_mono_16k(&[1, 2, 3], 384_001, 1, MAX_FILE_SAMPLES).is_err());
        assert!(to_mono_16k(&[1, 2, 3], 16_000, 0, MAX_FILE_SAMPLES).is_err());
        assert!(decode_wav(&wav_file(dir.path(), 16_000, 0, 100)).is_err());
        // Keine WAV-Datei: Media Foundation übernimmt
        let other = dir.path().join("x.mp3");
        std::fs::write(&other, b"ID3\x03\x00 kein RIFF, aber lang genug fuer den Kopf .....").unwrap();
        assert_eq!(decode_wav(&other), Ok(None));
    }

    #[test]
    fn native_mono_reuses_the_input_and_respects_the_limit() {
        let pcm = vec![i16::MIN, 0, i16::MAX, 42];
        let original = pcm.as_ptr();
        let mono = into_mono_16k(pcm, 16_000, 1, 3).unwrap();
        assert_eq!(mono, [i16::MIN, 0, i16::MAX]);
        assert_eq!(mono.as_ptr(), original);
        assert_eq!(into_mono_16k(vec![2, 4, -10, 0], 16_000, 2, 2).unwrap(), [3, -5]);
        assert!(into_mono_16k(vec![1], 16_000, 0, 1).is_err());
    }

    #[test]
    fn to_mono_16k_caps_the_output_before_allocating_and_resamples_correctly() {
        // kleinste zulässige Rate: 16-fach länger, aber nie über `max_samples`
        let long: Vec<i16> = vec![100; 100_000];
        assert_eq!(to_mono_16k(&long, 1_000, 1, 5_000).unwrap().len(), 5_000);
        assert_eq!(to_mono_16k(&long, 1_000, 1, usize::MAX).unwrap().len(), 1_600_000);
        assert_eq!(to_mono_16k(&long, 16_000, 1, 7).unwrap().len(), 7);
        // 48 kHz Stereo → 16 kHz mono: ein Drittel der Frames, Kanal-Mittelwert
        let stereo: Vec<i16> = (0..48_000).flat_map(|_| [1000i16, 3000]).collect();
        let mono = to_mono_16k(&stereo, 48_000, 2, MAX_FILE_SAMPLES).unwrap();
        assert_eq!(mono.len(), 16_000);
        assert!(mono.iter().all(|s| *s == 2000));
        assert_eq!(to_mono_16k(&[], 44_100, 2, MAX_FILE_SAMPLES), Ok(Vec::new()));
        let dir = tempfile::tempdir().unwrap();
        let ok = decode_wav(&wav_file(dir.path(), 8_000, 1, 8_000)).unwrap().unwrap();
        assert_eq!(ok.len(), 16_000);
    }

    #[test]
    fn secure_lock_is_fail_closed() {
        let field = |name: &str, pw: bool| UiaField { is_password: pw, is_edit: true, name: name.into(), ..UiaField::default() };
        let probe = |uia| FieldProbe { secure_desktop: Some(false), excluded: false, win32_password: false, uia };
        assert_eq!(secure_lock(&probe(UiaProbe::Field(field("Nachricht", false)))), None);
        assert_eq!(secure_lock(&probe(UiaProbe::NotAsked)), None);
        assert_eq!(secure_lock(&probe(UiaProbe::Failed)), Some(Lock::Unverifiable));
        assert_eq!(secure_lock(&probe(UiaProbe::Field(field("Nachricht", true)))), Some(Lock::PasswordField));
        assert_eq!(secure_lock(&probe(UiaProbe::Field(field("Kennwort eingeben", false)))), Some(Lock::Unverifiable));
        assert_eq!(secure_lock(&probe(UiaProbe::Field(field("PIN", false)))), Some(Lock::Unverifiable));
        assert_eq!(secure_lock(&probe(UiaProbe::Field(field("Spinner Notizen", false)))), None, "pin nur als ganzes Wort");
        let mut p = probe(UiaProbe::NotAsked);
        p.secure_desktop = None;
        assert_eq!(secure_lock(&p), Some(Lock::Unverifiable));
        p.secure_desktop = Some(true);
        assert_eq!(secure_lock(&p), Some(Lock::SecureDesktop));
        let mut p = probe(UiaProbe::NotAsked);
        p.excluded = true;
        assert_eq!(secure_lock(&p), Some(Lock::Excluded));
    }

    #[test]
    fn catch_up_only_mentions_the_clipboard_when_the_text_is_there() {
        assert!(catch_up_notice(0, 3, false).starts_with("Kein offenes Diktat"));
        let ok = catch_up_notice(3, 0, true);
        assert!(ok.starts_with("3 Diktate nachgeholt.") && ok.contains("liegt in der Zwischenablage"), "{ok}");
        let failed = catch_up_notice(1, 2, false);
        assert!(failed.starts_with("1 Diktat nachgeholt und im Verlauf gespeichert, 2 bleiben offen."), "{failed}");
        assert!(!failed.contains("liegt in der Zwischenablage"), "{failed}");
        assert!(failed.contains("nicht erreichbar"));
    }

    struct StubMic {
        held: Option<SafeRecorder>,
    }

    impl MicCapture for StubMic {
        fn start(&mut self, recorder: SafeRecorder, _tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
            self.held = Some(recorder);
            Ok(0)
        }
        fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
            self.held.take().map(|r| (r, None))
        }
    }

    #[test]
    fn escape_discards_audio_when_focus_moves_to_a_password_field() {
        let home = tempfile::tempdir().unwrap();
        let mut session = Session::new(RecordingStore::new(home.path()), StubMic { held: None });
        let binding = RecordingBinding::new(TriggerId::Primary, 1);
        let os = crate::insert::fake::FakeOs::with(|s| {
            s.foreground = Some(1);
            s.password_fields = vec![2];
        });
        let target = Target::Window(1);
        assert!(!os.password_at_target_or_foreground(target));
        session.press_bound(binding).unwrap();
        session.capture.held.as_mut().unwrap().write_block(&vec![100; 64_000]).unwrap();
        os.0.lock().unwrap().foreground = Some(2);
        let protected = os.password_at_target_or_foreground(target);
        assert_eq!(session.escape_bound(binding, protected).unwrap(), None);
        assert_eq!(std::fs::read_dir(home.path()).unwrap().count(), 0);
    }

    #[test]
    fn startup_keeps_five_recordings_recoverable_without_a_backlog_banner() {
        let home = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(home.path());
        assert_eq!(startup_notice("F9", &[]).as_deref(), Some("Tell läuft. F9 halten und sprechen."));
        let mut aborted = store.start(SAMPLE_RATE).unwrap();
        aborted.write_block(&vec![100; 64_000]).unwrap();
        let saved = aborted.abort().unwrap().unwrap();
        let pending = store.recover().unwrap();
        assert_eq!(startup_notice("F9", &pending), None);
        assert_eq!(store.open(&pending[0]).unwrap().id, saved.id);

        for _ in 0..4 {
            let mut ordinary = store.start(SAMPLE_RATE).unwrap();
            ordinary.write_block(&[100; 1600]).unwrap();
            ordinary.finish().unwrap();
        }
        let pending = store.recover().unwrap();
        assert_eq!(pending.len(), 5);
        assert!(pending.iter().all(|p| store.open(p).is_ok()));
        assert_eq!(startup_notice("F9", &pending), None);
    }

    #[test]
    fn confirmed_escape_preserves_only_its_own_long_spool_without_delivery() {
        let home = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(home.path());
        let mut session = Session::new(store, StubMic { held: None });
        let first = RecordingBinding::new(TriggerId::Primary, 1);
        let second = RecordingBinding::new(TriggerId::Primary, 2);
        session.press_bound(first).unwrap();
        session.capture.held.as_mut().unwrap().write_block(&[100; 48_000]).unwrap();
        assert_eq!(session.escape_bound(first, false).unwrap(), None);
        assert!(session.store.recover().unwrap().is_empty());
        session.press_bound(second).unwrap();
        session.capture.held.as_mut().unwrap().write_block(&vec![100; 480_000]).unwrap();
        assert_eq!(session.escape_bound(first, false).unwrap(), None);
        assert!(session.is_recording());
        session.capture.held.as_mut().unwrap().write_block(&[101; 1600]).unwrap();
        let saved = session.escape_bound(second, false).unwrap().unwrap();
        assert_eq!(saved.samples, 481_600);
        assert!(!session.is_recording());
        assert_eq!(session.release_bound(second), Released::Idle);
        assert!(!session.store.recover().unwrap()[0].auto_recover());

        let protected = RecordingBinding::new(TriggerId::Primary, 3);
        session.press_bound(protected).unwrap();
        session.capture.held.as_mut().unwrap().write_block(&vec![100; 480_000]).unwrap();
        assert_eq!(session.escape_bound(protected, true).unwrap(), None);
        let pending = session.store.recover().unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].id, saved.id);
    }

    #[test]
    fn stale_release_and_cancel_of_an_older_press_never_touch_the_next_recording() {
        let home = tempfile::tempdir().unwrap();
        let store = RecordingStore::new(home.path());
        let mut session = Session::new(store, StubMic { held: None });
        let first = RecordingBinding::new(TriggerId::Primary, 1);
        let second = RecordingBinding::new(TriggerId::Primary, 2);
        session.press_bound(first).unwrap();
        assert_eq!(session.active_binding(), Some(first));
        assert_eq!(session.release_bound(second), Released::Idle, "fremde Kennung beendet nichts");
        assert!(session.is_recording());
        session.cancel_bound(second);
        assert!(session.is_recording(), "verspätetes Cancel einer anderen Kennung verwirft nicht");
        assert_eq!(session.release_bound(first), Released::TooShort);
        assert!(!session.is_recording());

        // Schneller Doppeltap: altes Release/Cancel kommt nach dem neuen Start an
        session.press_bound(first).unwrap();
        assert!(matches!(session.release_bound(first), Released::TooShort));
        session.press_bound(second).unwrap();
        assert_eq!(session.release_bound(first), Released::Idle, "altes Loslassen lässt die neue Aufnahme laufen");
        assert!(session.is_recording());
        session.cancel_bound(first);
        assert!(session.is_recording(), "altes Cancel bricht die neue Aufnahme nicht ab");
        assert_eq!(session.release_bound(second), Released::TooShort);
        assert_eq!(session.release_bound(second), Released::Idle, "doppeltes Loslassen ist harmlos");
    }

    /// Immer dieselbe Antwort, gewählt sind Deutsch und Englisch
    struct GermanEnglish(Result<&'static str, &'static str>);
    impl AsrEngine for GermanEnglish {
        fn name(&self) -> String {
            "de,en".into()
        }
        fn languages(&self) -> tell_core::asr::LanguageSelection {
            tell_core::asr::LanguageSelection::parse("de,en")
        }
        fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
            self.0.map(str::to_string).map_err(|part| AsrError::Incomplete { text: part.into(), reason: "abgebrochen".into() })
        }
    }

    /// Der Zähler im Infobereich nach jedem Ausgang: Inkognito vergisst auch `.done.wav`, trotzdem bleibt kein offenes Diktat stehen
    #[test]
    fn the_open_count_drops_as_soon_as_no_audio_waits() {
        for (recognized, incognito, still_open) in [
            (Ok("Hallo"), false, false),
            (Ok("Hallo"), true, false),
            (Ok("Hallo 先生"), true, false),
            (Ok("Hallo 先生"), false, true),
        ] {
            let home = tempfile::tempdir().unwrap();
            let store = RecordingStore::new(home.path().join("rec"));
            let mut recorder = store.start(SAMPLE_RATE).unwrap();
            recorder.write_block(&vec![500i16; 64_000]).unwrap();
            let rec = recorder.finish().unwrap();
            let mut open = HashSet::from([rec.id.clone(), "rec-andere".to_string()]);
            std::fs::write(store.dir().join("rec-andere.wav"), "x").unwrap();
            let injector = SafeInjector::new(crate::insert::fake::FakeOs::with(|s| s.foreground = Some(5)), true);
            let ctx = DictationContext { incognito, ..Default::default() };
            deliver_with(&store, home.path(), &rec, &GermanEnglish(recognized), &injector, Target::Window(5), &ctx);
            settle_pending(&mut open, store.dir(), &rec.id);
            assert_eq!(open.contains(&rec.id), still_open, "{recognized:?}, inkognito: {incognito}");
            assert_eq!(open.len(), store.pending().len(), "{recognized:?}, inkognito: {incognito}: so viele, wie wirklich offen sind");
        }
        // Zurückgestellt (`.hang.wav`) wartet weiter, vergessen nicht mehr
        let dir = tempfile::tempdir().unwrap();
        let mut open = HashSet::from(["rec-1".to_string()]);
        std::fs::write(dir.path().join("rec-1.hang.wav"), "x").unwrap();
        settle_pending(&mut open, dir.path(), "rec-1");
        assert!(open.contains("rec-1"));
        std::fs::remove_file(dir.path().join("rec-1.hang.wav")).unwrap();
        settle_pending(&mut open, dir.path(), "rec-1");
        assert!(open.is_empty());
    }

    #[test]
    fn a_recording_in_work_is_not_deleted_until_the_work_ends() {
        let live = LiveIds::default();
        let deleted = AtomicU64::new(0);
        let delete = || -> Result<(), RpcError> {
            deleted.fetch_add(1, Ordering::SeqCst);
            Ok(())
        };
        let claim = Claim::take(&live, "rec-1").unwrap();
        assert!(Claim::take(&live, "rec-1").is_none(), "nur einer arbeitet daran");
        assert_eq!(delete_unless_live(&live, "rec-1", &delete).unwrap_err().0, 409);
        assert_eq!(deleted.load(Ordering::SeqCst), 0);
        delete_unless_live(&live, "rec-2", &delete).unwrap();
        drop(claim);
        delete_unless_live(&live, "rec-1", &delete).unwrap();
        assert_eq!(deleted.load(Ordering::SeqCst), 2);
        let panicked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _claim = Claim::take(&live, "rec-1").unwrap();
            panic!("Erkennung bricht ab");
        }));
        assert!(panicked.is_err() && live.lock().unwrap().is_empty(), "ein Panic gibt die Aufnahme frei");
    }

    /// Fremde Schrift durch die ganze Zustellung: normal bleiben Audio und Rohtext zum Nachholen, inkognito bleibt nichts.
    #[test]
    fn foreign_script_keeps_the_recording_normally_and_leaves_nothing_in_incognito() {
        for recognized in [Ok("Hallo 先生"), Err("Hallo 先生")] {
            for partial in [false, true] {
                for incognito in [false, true] {
                    let what = format!("{recognized:?}, Teilaufnahme: {partial}, inkognito: {incognito}");
                    let home = tempfile::tempdir().unwrap();
                    let store = RecordingStore::new(home.path().join("rec"));
                    let mut recorder = store.start(SAMPLE_RATE).unwrap();
                    recorder.write_block(&vec![500i16; 64_000]).unwrap();
                    if partial {
                        recorder.mark_partial();
                    }
                    let rec = recorder.finish().unwrap();
                    assert_eq!(rec.partial(), partial);
                    std::fs::write(store.dir().join(format!("{}.meta.json", rec.id)), "{}").unwrap();
                    let injector = SafeInjector::new(crate::insert::fake::FakeOs::with(|s| s.foreground = Some(5)), true);
                    let ctx = DictationContext { incognito, ..Default::default() };
                    let (report, webhooks) = observe_dictation_created(|| {
                        deliver_with(&store, home.path(), &rec, &GermanEnglish(recognized), &injector, Target::Window(5), &ctx)
                    });
                    assert_eq!((&report.text, &report.rescue, &report.literal, webhooks.len()), (&None, &None, &None, 0), "{what}");
                    let os = injector.os().0.lock().unwrap();
                    assert!(os.typed.is_empty() && os.clipboard == Some(crate::insert::ClipboardContent::Empty), "{what}: nichts eingefügt, nichts kopiert");
                    let notice = report.notice.unwrap();
                    assert!(notice.starts_with("Nicht verstanden."), "{what}: {notice}");
                    if incognito {
                        let left: Vec<_> = std::fs::read_dir(store.dir()).unwrap().map(|e| e.unwrap().file_name()).collect();
                        assert!(left.is_empty(), "{what}: {left:?}");
                        assert!(notice.contains("Inkognito sichert keine Aufnahme"), "{what}: {notice}");
                    } else {
                        assert!(rec.wav.exists(), "{what}");
                        assert_eq!(std::fs::read_to_string(rec.raw_text_path()).unwrap(), "Hallo 先生", "{what}");
                        assert!(notice.contains("bleibt im Verlauf"), "{what}: {notice}");
                    }
                }
            }
        }
    }

    #[test]
    fn a_warning_marks_the_recording_partial_and_delivery_does_not_type_it_blindly() {
        struct WarningMic(Option<SafeRecorder>);
        impl MicCapture for WarningMic {
            fn start(&mut self, recorder: SafeRecorder, _tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
                self.0 = Some(recorder);
                Ok(0)
            }
            fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
                self.0.take().map(|r| (r, Some("Das Mikrofon wurde getrennt.".into())))
            }
        }
        let home = tempfile::tempdir().unwrap();
        let dir = home.path().join("rec");
        let store = RecordingStore::new(&dir);
        let mut session = Session::new(RecordingStore::new(&dir), WarningMic(None));
        session.press().unwrap();
        // Mindestens ein Block, damit die Aufnahme nicht als „kein Ton“ verworfen wird.
        session.capture.0.as_mut().unwrap().write_block(&vec![500i16; 3200]).unwrap();
        let rec = match session.release() {
            Released::ReadyWithWarning(rec, w) => {
                assert!(w.contains("getrennt"));
                rec
            }
            other => panic!("{other:?}"),
        };
        assert!(rec.partial(), "Teilaufnahme ist klar markiert: {}", rec.id);
        assert!(rec.id.ends_with("-teil"));
        let injector = SafeInjector::new(crate::insert::fake::FakeOs::with(|s| s.foreground = Some(5)), true);
        let report = deliver(&store, home.path(), &rec, &tell_core::asr::MockAsr::text("abgeschnitten"), &injector, Target::Window(5));
        assert!(report.text.is_some());
        let os = injector.os().0.lock().unwrap();
        assert!(os.typed.is_empty(), "Teilaufnahme wird nicht blind getippt");
        assert_eq!(os.clipboard, Some(crate::insert::ClipboardContent::Text("abgeschnitten".into())));
        drop(os);
        let notice = report.notice.unwrap();
        assert!(notice.contains("unvollständig") && notice.contains("wiederherstellbar"), "{notice}");
        assert!(report.on_clipboard);
        assert!(rec.text_path().exists(), "Text bleibt im Verlauf");
        assert!(rec.wav.exists(), "Teilaufnahme bleibt als offene .wav erhalten");
        assert!(!rec.done_path().exists(), "Teilaufnahme wird nicht vorschnell als .done weggeräumt");
    }

    #[test]
    fn explicit_cancel_and_too_short_tell_the_microphone_apart() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        struct TrackingMic {
            held: Option<SafeRecorder>,
            cancels: Arc<AtomicUsize>,
            discards: Arc<AtomicUsize>,
        }
        impl MicCapture for TrackingMic {
            fn start(&mut self, recorder: SafeRecorder, _tap: Option<Sender<Vec<i16>>>) -> Result<u64, (Option<SafeRecorder>, String)> {
                self.held = Some(recorder);
                Ok(0)
            }
            fn stop(&mut self) -> Option<(SafeRecorder, Option<String>)> {
                self.held.take().map(|r| (r, None))
            }
            fn cancel_capture(&mut self) -> Option<(SafeRecorder, Option<String>)> {
                self.cancels.fetch_add(1, Ordering::SeqCst);
                self.held.take().map(|r| (r, None))
            }
            fn discard_warm(&mut self) {
                self.discards.fetch_add(1, Ordering::SeqCst);
            }
        }
        let home = tempfile::tempdir().unwrap();
        let cancels = Arc::new(AtomicUsize::new(0));
        let discards = Arc::new(AtomicUsize::new(0));
        let mic = TrackingMic { held: None, cancels: cancels.clone(), discards: discards.clone() };
        let mut session = Session::new(RecordingStore::new(home.path()), mic);
        let binding = RecordingBinding::new(TriggerId::Primary, 7);
        session.press_bound(binding).unwrap();
        session.cancel_bound(binding);
        assert_eq!(cancels.load(Ordering::SeqCst), 1);
        assert_eq!(discards.load(Ordering::SeqCst), 0);

        session.press_bound(binding).unwrap();
        assert_eq!(session.release_bound_at(binding, Some(Duration::from_secs(1))), Released::NoAudio);
        assert_eq!(discards.load(Ordering::SeqCst), 1, "verworfene Leer-Aufnahme leert Ring und Warmbetrieb");
        assert_eq!(cancels.load(Ordering::SeqCst), 1);
    }

    /// Zwei Auto-Lern-Vorgänge: der Knopf des ersten Hinweises darf das zweite Gelernte nicht wegnehmen
    #[test]
    fn a_stale_undo_never_removes_what_was_learned_later() {
        let home = tempfile::tempdir().unwrap();
        let alias = |heard: &str| GlossaryStore::at_home(home.path()).load().aliases.get(heard).cloned();
        let learn = |heard: &str, canonical: &str| {
            let (raw, fixed) = (format!("das läuft auf {heard}"), format!("das läuft auf {canonical}"));
            let event = learn_from_correction(home.path(), &raw, &raw, &fixed);
            assert_eq!(event.pairs.len(), 1, "{event:?}");
            assert_eq!(alias(heard).as_deref(), Some(canonical));
            event.undo_action().expect("rücknehmbar").id
        };
        let first = learn("super base", "SupaBase");
        let second = learn("git hub", "GitHub");
        assert_ne!(first, second);
        assert!(is_undo_learned_action(&first) && !is_undo_learned_action("learned-undone"));

        assert!(undo_last_learned_if(home.path(), &first).is_empty(), "veraltetes Rückgängig");
        assert_eq!(alias("git hub").as_deref(), Some("GitHub"));
        assert_eq!(alias("super base").as_deref(), Some("SupaBase"));

        assert_eq!(undo_last_learned_if(home.path(), &second).len(), 1, "das eigene Rückgängig geht danach noch");
        assert_eq!(alias("git hub"), None);
        assert_eq!(alias("super base").as_deref(), Some("SupaBase"));
        assert!(undo_last_learned_if(home.path(), &second).is_empty(), "nur einmal");
    }

    /// Eintrag einer älteren Version (Liste ohne Kennung): nur das allgemeine „Rückgängig“ nimmt ihn zurück
    #[test]
    fn undo_reads_the_list_format_of_older_versions() {
        let home = tempfile::tempdir().unwrap();
        let event = learn_from_correction(home.path(), "auf git hub", "auf git hub", "auf GitHub");
        std::fs::write(last_learned_path(home.path()), serde_json::to_vec(&event.pairs).unwrap()).unwrap();
        assert!(undo_last_learned_if(home.path(), event.id.as_deref().unwrap()).is_empty());
        assert_eq!(undo_last_learned(home.path()), event.pairs);
        assert!(undo_last_learned(home.path()).is_empty());
    }

    #[test]
    fn bluetooth_enumerators() {
        for n in ["BTHENUM", "BTHHFENUM", "bthledevice", " BTHENUM "] {
            assert!(is_bluetooth_enumerator(n), "{n}");
        }
        for n in ["USB", "HDAUDIO", "MMDEVAPI", "INTELAUDIO", ""] {
            assert!(!is_bluetooth_enumerator(n), "{n}");
        }
    }
}
