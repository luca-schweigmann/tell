//! Eine Aufnahme vom Tastendruck bis zur fertigen WAV. Das Mikrofon schreibt direkt in den `SafeRecorder`, also liegt jede
//! Sekunde schon während der Aufnahme auf der Platte. Mit `with_early` erkennt ein eigener Thread schon während des Sprechens
//! (wie der Linux-Dienst); `deliver_guarded` erkennt danach nur den Rest. Beide teilen sich ein `DecodeGate` (nie zwei
//! Erkennungen gleichzeitig, die Zustellung hat Vorrang), und jedes Stück (höchstens 30 s) hat seine eigene Zeitgrenze, damit
//! eine hängende Erkennung kein späteres Diktat blockiert. Die Zustellung (Erkennung, Nachbearbeitung, Einfügen) übernimmt
//! `RecordingStore::deliver`.

use crate::insert::{InsertOs, Outcome, SafeInjector, Target, NOTICE_HISTORY_ONLY};
use std::path::Path;
use std::sync::mpsc::Sender;
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;
use tell_core::asr::{AsrEngine, AsrError, Continued, DecodeGate, Early, Gated, SharedEngine, Watchdog};
use tell_core::glossary::GlossaryStore;
use tell_core::pipeline;
use tell_core::recorder::{DeliverError, Recording, RecordingStore, SafeRecorder};
use tell_core::snippets::{self, PlaceholderValues, SnippetStore};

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
}

#[derive(Debug, PartialEq)]
pub enum Released {
    /// Kein Diktat lief
    Idle,
    TooShort,
    Ready(Recording),
    /// Die Aufnahme ist gesichert, aber unvollständig (Mikrofon fiel aus); sie wird trotzdem zugestellt.
    ReadyWithWarning(Recording, String),
    Failed(String),
}

pub struct Session<C: MicCapture> {
    store: RecordingStore,
    capture: C,
    recording: bool,
    pre_roll: u64,
    source: Option<(EngineSource, Arc<DecodeGate>)>,
    patience: Duration,
    early: Option<JoinHandle<Early>>,
}

impl<C: MicCapture> Session<C> {
    pub fn new(store: RecordingStore, capture: C) -> Self {
        Self { store, capture, recording: false, pre_roll: 0, source: None, patience: PATIENCE, early: None }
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

    pub fn press(&mut self) -> Result<(), String> {
        if self.recording {
            return Ok(());
        }
        let recorder = self.store.start(SAMPLE_RATE).map_err(|e| format!("Aufnahme lässt sich nicht anlegen: {e}"))?;
        let (tap, early) = match &self.source {
            Some((source, gate)) => {
                let (source, patience) = (source.clone(), self.patience);
                let guarded = move || source().map(|e| Arc::new(Watchdog::new(e, patience)) as SharedEngine);
                let (tx, handle) = Early::spawn(guarded, SAMPLE_RATE, Some(gate.clone()));
                (Some(tx), Some(handle))
            }
            None => (None, None),
        };
        match self.capture.start(recorder, tap) {
            Ok(pre_roll) => {
                (self.recording, self.pre_roll, self.early) = (true, pre_roll, early);
                Ok(())
            }
            Err((recorder, e)) => {
                if let Some(r) = recorder {
                    r.discard();
                }
                Err(e)
            }
        }
    }

    pub fn release(&mut self) -> Released {
        if !std::mem::take(&mut self.recording) {
            return Released::Idle;
        }
        let Some((recorder, warning)) = self.capture.stop() else {
            // Der Aufnahme-Thread ist weg; was er geschrieben hat, holt `recover()` beim nächsten Start.
            return Released::Failed("Das Mikrofon hat nicht mehr geantwortet. Die Aufnahme ist gesichert und wird beim nächsten Start gerettet.".into());
        };
        let spoken = recorder.samples().saturating_sub(std::mem::take(&mut self.pre_roll)) as f64 / SAMPLE_RATE as f64;
        if spoken < MIN_SECONDS && warning.is_none() {
            self.early = None;
            recorder.discard();
            return Released::TooShort;
        }
        if recorder.samples() == 0 {
            self.early = None;
            recorder.discard();
            return Released::Failed(warning.unwrap_or_else(|| "Das Mikrofon hat keinen Ton geliefert.".into()));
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
        if !std::mem::take(&mut self.recording) {
            return;
        }
        (self.pre_roll, self.early) = (0, None);
        if let Some((recorder, _)) = self.capture.stop() {
            recorder.discard();
        }
    }
}

/// Nachbearbeitung wie im Kern-CLI: Glossar und Snippets aus dem Datenordner
pub fn finish_text(home: &Path, raw: &str) -> String {
    let glossary = GlossaryStore::at_home(home).load();
    let snips = SnippetStore::at_home(home).active();
    let values = PlaceholderValues::now();
    let fill = |t: &str| snippets::fill_placeholders(t, &values);
    pipeline::finish(raw, &glossary, &snips, &[], &fill).text
}

/// Was nach einer Zustellung in der Pille steht (`None` = Text ist normal angekommen)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub text: Option<String>,
    pub notice: Option<String>,
    /// Liegt der Text nach der Zustellung in der Zwischenablage?
    pub on_clipboard: bool,
}

/// Erkennen, nachbearbeiten, speichern, einfügen. Jeder Ausgang lässt Audio und, sobald vorhanden, Text im Verlauf.
pub fn deliver<O: InsertOs>(store: &RecordingStore, home: &Path, rec: &Recording, asr: &dyn AsrEngine, injector: &SafeInjector<O>, target: Target) -> Report {
    injector.arm(target);
    let post = |raw: &str| finish_text(home, raw);
    let result = store.deliver(rec, asr, &post, injector);
    // Text steht im Verlauf (eingefügt oder nur gespeichert): `dictation.created` für Webhooks. Ohne `webhooks.json` kostet das
    // einen Dateizugriff, mit aktivem Endpunkt läuft alles weitere in eigenen Threads.
    match &result {
        Ok(d) => tell_core::webhooks::dictation_created(home, store.dir(), &d.id, &d.text),
        Err(DeliverError::Inject { text, .. }) => tell_core::webhooks::dictation_created(home, store.dir(), &rec.id, text),
        Err(_) => {}
    }
    match result {
        Ok(d) => {
            let outcome = injector.take_outcome();
            Report { text: Some(d.text), notice: outcome.and_then(Outcome::notice).map(str::to_string), on_clipboard: outcome.is_some_and(Outcome::on_clipboard) }
        }
        Err(DeliverError::Inject { text, .. }) => Report { text: Some(text), notice: Some(NOTICE_HISTORY_ONLY.into()), on_clipboard: false },
        Err(DeliverError::NothingRecognized { .. }) => failed("Nichts erkannt. Die Aufnahme bleibt im Verlauf.".into()),
        Err(DeliverError::Asr { source: AsrError::Hung(why), .. }) => {
            failed(format!("Die Erkennung hing ({why}). Deine Aufnahme ist gesichert, Tell startet die Erkennung neu. Nachholen: Tray-Menü → Offene Diktate nachholen."))
        }
        Err(DeliverError::Asr { source, .. }) => failed(format!("Erkennung nicht möglich ({source}). Die Aufnahme ist gesichert (Tray-Menü → Offene Diktate nachholen).")),
        Err(e) => failed(format!("{e}")),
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
        format!("{count} nachgeholt und im Verlauf gespeichert{open}. Die Zwischenablage war nicht erreichbar (Tray-Menü → Letztes Diktat kopieren).")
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
