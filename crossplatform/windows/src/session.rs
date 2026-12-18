//! Eine Aufnahme vom Tastendruck bis zur fertigen WAV. Das Mikrofon schreibt direkt in den `SafeRecorder`, also liegt jede
//! Sekunde schon während der Aufnahme auf der Platte. Mit `with_early` erkennt ein eigener Thread schon während des Sprechens
//! (wie der Linux-Dienst); `deliver_guarded` erkennt danach nur den Rest. Beide teilen sich ein `DecodeGate` (nie zwei
//! Erkennungen gleichzeitig, die Zustellung hat Vorrang), und jedes Stück (höchstens 30 s) hat seine eigene Zeitgrenze, damit
//! eine hängende Erkennung kein späteres Diktat blockiert. Die Zustellung (Erkennung, Nachbearbeitung, Einfügen) übernimmt
//! `RecordingStore::deliver`.

use crate::insert::{InsertOs, Outcome, SafeInjector, Target, NOTICE_HISTORY_ONLY};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime};
use tell_core::asr::{AsrEngine, AsrError, Continued, DecodeGate, Early, Gated, SharedEngine, Watchdog};
use tell_core::config::Config;
use tell_core::glossary::{GlossaryData, GlossaryStore};
use tell_core::home::Paths;
use tell_core::pipeline::{self, PostprocessStyle};
use tell_core::platform::{TextInjector, TriggerId};
use tell_core::recorder::{DeliverError, Recording, RecordingStore, SafeRecorder};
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
        self.cancel_inner();
    }

    /// Nur der Abbruch genau dieser Bindung verwirft die Aufnahme; ein verspätetes älteres Cancel wird ignoriert.
    pub fn cancel_bound(&mut self, binding: RecordingBinding) {
        if self.active_binding != Some(binding) {
            return;
        }
        self.active_binding = None;
        self.cancel_inner();
    }

    fn cancel_inner(&mut self) {
        if !std::mem::take(&mut self.recording) {
            return;
        }
        if let Some(f) = self.early_finish.as_ref() {
            f.store(true, Ordering::SeqCst);
        }
        (self.pre_roll, self.early, self.early_finish) = (0, None, None);
        if let Some((recorder, _)) = self.capture.cancel_capture() {
            recorder.discard();
        }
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

/// Nachbearbeitung wie im Kern-CLI: unveränderlicher Arc-Snapshot von Glossar, Snippets und Stil (`auto` / `light` / `raw`)
pub fn finish_text(home: &Path, raw: &str) -> String {
    let res = load_cached_resources(home);
    let values = PlaceholderValues::now();
    let fill = |t: &str| snippets::fill_placeholders(t, &values);
    pipeline::finish_with_style(raw, &res.glossary, &res.snippets, &[], &fill, res.style).text
}

/// Was nach einer Zustellung in der Pille steht (`None` = Text ist normal angekommen)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub text: Option<String>,
    pub notice: Option<String>,
    /// Liegt der Text nach der Zustellung in der Zwischenablage?
    pub on_clipboard: bool,
}

/// Hinweis bei einer unvollständigen Teilaufnahme: Text landet im Verlauf (und nach Möglichkeit in der Zwischenablage), wird
/// aber nicht blind in ein Fenster getippt; die Aufnahme bleibt als Teilaufnahme gesichert.
pub fn partial_notice(on_clipboard: bool) -> &'static str {
    if on_clipboard {
        "Die Aufnahme ist unvollständig (Teilaufnahme) und bleibt wiederherstellbar gespeichert. Der bisher erkannte Text wurde nicht automatisch eingefügt und liegt im Verlauf sowie in der Zwischenablage."
    } else {
        "Die Aufnahme ist unvollständig (Teilaufnahme) und bleibt wiederherstellbar gespeichert. Der bisher erkannte Text wurde nicht automatisch eingefügt und steht im Verlauf."
    }
}

/// Fehler eines Erkennungs-/Zustelllaufs in die Pille übersetzen; die Aufnahme bleibt in jedem Fall gesichert.
fn report_failure(rec: &Recording, result: DeliverError, outcome: Option<Outcome>) -> Report {
    match result {
        DeliverError::Inject { text, .. } => Report { text: Some(text), notice: Some(NOTICE_HISTORY_ONLY.into()), on_clipboard: false },
        DeliverError::NothingRecognized { .. } => failed("Nichts erkannt. Die Aufnahme bleibt im Verlauf.".into()),
        DeliverError::Asr { source: AsrError::Hung(_), .. } => {
            failed("Die Erkennung hing. Deine Aufnahme ist gesichert, Tell startet die Erkennung neu. Nachholen: Infobereich → Offene Diktate nachholen.".into())
        }
        DeliverError::Asr { source: AsrError::Incomplete { text, reason }, .. } => {
            if !text.trim().is_empty() {
                let _ = tell_core::fsutil::write_atomic(&rec.text_path(), text.as_bytes());
            }
            Report {
                text: (!text.trim().is_empty()).then_some(text),
                notice: Some(format!("Die Erkennung wurde unvollständig abgeschnitten ({reason}). Aufnahme und Teiltext bleiben lokal gesichert.")),
                on_clipboard: false,
            }
        }
        DeliverError::Asr { .. } => failed("Erkennung nicht möglich. Die Aufnahme ist gesichert (Infobereich → Offene Diktate nachholen).".into()),
        DeliverError::Stuck { .. } => {
            failed("Die Erkennung hing und die Aufnahme ließ sich nicht beiseitelegen. Schaffe etwas Platz; die Aufnahme ist gesichert.".into())
        }
        // Nach erfolgreichem Einfügen kann nur noch `mark_done()` scheitern: das ist kein Diktatfehler, der Text steht
        // bereits in der App (und im Verlauf); nur das Aufräumen der WAV-Datei wird getrennt gemeldet.
        DeliverError::Io(e) if outcome.is_some() => {
            let outcome = outcome.unwrap();
            let text = std::fs::read_to_string(rec.text_path()).ok().filter(|t| !t.trim().is_empty());
            Report {
                text,
                notice: Some(format!("Eingefügt, aber die Aufnahme ließ sich nicht als zugestellt markieren ({e}). Der Text steht im Verlauf.")),
                on_clipboard: outcome.on_clipboard(),
            }
        }
        DeliverError::Io(_) | DeliverError::Persist { .. } => failed("Das Diktat ist fehlgeschlagen. Die Aufnahme ist gesichert.".into()),
    }
}

/// Erkennen, nachbearbeiten, speichern, einfügen. Jeder Ausgang lässt Audio und, sobald vorhanden, Text im Verlauf.
/// Ein späterer Wechsel ins Passwortfeld löscht eine ursprünglich zulässige Aufnahme nie: `SafeInjector` prüft den
/// aktuellen Feldkontext unmittelbar vor der Eingabe und speichert den Text nur lokal (weder Tastatur noch Zwischenablage).
pub fn deliver<O: InsertOs>(store: &RecordingStore, home: &Path, rec: &Recording, asr: &dyn AsrEngine, injector: &SafeInjector<O>, target: Target) -> Report {
    let partial = rec.partial();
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
    let post = |raw: &str| finish_text(home, raw);
    if partial {
        // Teilaufnahmen bleiben als offene `.wav` erhalten (nicht vorzeitig als `.done` wegräumbar).
        let text = match store.transcribe_only(rec, asr, &post) {
            Ok(text) => text,
            Err(e) => return report_failure(rec, e, injector.take_outcome()),
        };
        tell_core::webhooks::dictation_created(home, store.dir(), &rec.id, &text);
        if let Err(e) = injector.insert(&text) {
            return report_failure(rec, DeliverError::Inject { wav: rec.wav.clone(), txt: rec.text_path(), text, source: e }, None);
        }
        let outcome = injector.take_outcome();
        let on_clipboard = outcome.is_some_and(Outcome::on_clipboard);
        return Report { text: Some(text), notice: Some(partial_notice(on_clipboard).to_string()), on_clipboard };
    }
    let result = store.deliver(rec, asr, &post, injector);
    match &result {
        Ok(d) => tell_core::webhooks::dictation_created(home, store.dir(), &d.id, &d.text),
        Err(DeliverError::Inject { text, .. }) => tell_core::webhooks::dictation_created(home, store.dir(), &rec.id, text),
        Err(DeliverError::Asr { source: AsrError::Incomplete { text, .. }, .. }) if !text.trim().is_empty() => {
            tell_core::webhooks::dictation_created(home, store.dir(), &rec.id, text);
        }
        Err(_) => {}
    }
    match result {
        Ok(d) => {
            let outcome = injector.take_outcome();
            let on_clipboard = outcome.is_some_and(Outcome::on_clipboard);
            Report { text: Some(d.text), notice: outcome.and_then(Outcome::notice).map(str::to_string), on_clipboard }
        }
        Err(e) => report_failure(rec, e, injector.take_outcome()),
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
    let early = early.and_then(|h| h.join().ok());
    let early_hung = early.as_ref().is_some_and(Early::hung);
    let dog = Arc::new(Watchdog::new(engine, patience));
    let rest = Continued::new(dog.clone(), early);
    let report = deliver(store, home, rec, &Gated::new(&rest, gate), injector, target);
    (report, early_hung || dog.hung())
}

fn failed(notice: String) -> Report {
    Report { text: None, notice: Some(notice), on_clipboard: false }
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
