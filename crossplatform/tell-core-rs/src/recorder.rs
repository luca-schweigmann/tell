//! `SafeRecorder`: die Audio-Sicherheit-Invariante („Kein Diktat geht verloren“).
//!
//! 1. PCM-Blöcke gehen sofort in `<id>.wav.part` auf die Platte; nach jedem Block steht die Länge im WAV-Kopf, sodass die Datei
//!    auch nach einem Absturz ohne `finish` ein gültiges, vollständiges WAV ist (`recover()` setzt den Kopf zur Sicherheit
//!    nochmal aus der Dateigröße).
//! 2. Erst danach läuft die Erkennung. Der erkannte Text wird **vor** dem Einfügen atomar nach `<id>.txt` geschrieben.
//! 3. Jeder Fehlerpfad (Erkennung, leeres Ergebnis, Einfügen) lässt Audio und, soweit vorhanden, Text wiederherstellbar zurück.
//!    Erst nach erfolgreichem Einfügen wird die Aufnahme zu `<id>.done.wav` (Status „delivered“).
//!
//! Aufräumen wie Tell macOS: von den zugestellten Aufnahmen (`<id>.done.wav`) bleiben die neuesten 5 und keine länger als 7 Tage;
//! der Text daneben bleibt als Verlauf. Offene Aufnahmen (`.wav`, `.wav.part`) löscht das Aufräumen nie.
//!
//! Eine laufende Aufnahme hält ihre Datei gesperrt, `recover()` fasst sie deshalb nie an. Lässt sie sich nicht weiter speichern,
//! endet ihr Name auf `-teil`.
//!
//! Dateien je Sitzung: `<id>.wav.part` → `<id>.wav` → `<id>.txt` (finaler Text, vor dem Einfügen) → `<id>.raw.txt`
//! (Erkennung, danach/Diagnose) → `<id>.done.wav`.
//! Hing die Erkennung an einer Aufnahme (Zeitgrenze), markiert `<id>.quarantine` sie: das automatische Nachholen beim Start
//! lässt sie aus (sonst hinge jeder Neustart wieder an ihr), `tell recover --transcribe` versucht sie zuletzt. Lässt sich die
//! Markierung nicht anlegen (Platte voll), wird die Aufnahme selbst zu `<id>.hang.wav` (Umbenennen braucht keinen Platz);
//! scheitert auch das, meldet `DeliverError::Stuck` den Speicherfehler, statt sie beim nächsten Start wieder anzustoßen.
//! Nicht verstanden (Schrift, die keine gewählte Sprache benutzt): `<id>.raw.txt` ohne `<id>.txt` neben der offenen WAV. Auch
//! das automatische Nachholen lässt sie aus, sonst hörte jeder Neustart dasselbe noch einmal.
//! Modellaufrufe und Einfügen laufen über die Traits `AsrEngine` und `TextInjector` (in Tests gemockt).

use crate::asr::{AsrEngine, AsrError, AsrOutcome, AsrStatus};
use crate::fsutil::{ensure_private_dir, set_mode, short_id, write_atomic};
use crate::platform::{InjectError, TextInjector};
use crate::wav;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Debug, thiserror::Error)]
pub enum RecorderError {
    #[error("Dateifehler: {0}")]
    Io(#[from] io::Error),
}

const PARTIAL: &str = "-teil";
/// Endung einer Aufnahme, an der die Erkennung hing und deren Markierung sich nicht anlegen ließ
const HUNG_WAV: &str = ".hang.wav";
/// Kürzere liegengebliebene Aufnahmen (16-kHz-Samples) rettet `recover` nicht: zu kurz für die Erkennung (siehe `asr::MIN_DECODE_SAMPLES`)
const MIN_RECOVER_SAMPLES: u64 = crate::asr::MIN_DECODE_SAMPLES as u64;
/// So viele zugestellte Aufnahmen bleiben liegen (Tell macOS: `keepDoneNewest`)
pub const KEEP_DONE: usize = 5;
/// Ältere zugestellte Aufnahmen werden gelöscht (Tell macOS: `maxAge`)
pub const MAX_DONE_AGE: Duration = Duration::from_secs(7 * 24 * 3600);
/// Nicht jede Zustellung soll die `.done.wav`-Liste komplett scannen: gebündelt alle so vielen Erfolge.
const PRUNE_EVERY: usize = 8;
const PRUNE_INTERVAL: Duration = Duration::from_secs(3600);

/// Eine fertig gesicherte Aufnahme (WAV liegt abgeschlossen auf der Platte)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Recording {
    pub id: String,
    pub wav: PathBuf,
    pub samples: u64,
    pub sample_rate: u32,
}

impl Recording {
    /// Die Aufnahme brach ab, weil sie sich nicht weiter speichern ließ
    pub fn partial(&self) -> bool {
        self.id.ends_with(PARTIAL)
    }
    pub fn seconds(&self) -> f64 {
        self.samples as f64 / self.sample_rate.max(1) as f64
    }
    pub fn raw_text_path(&self) -> PathBuf {
        sibling(&self.wav, &self.id, "raw.txt")
    }
    pub fn text_path(&self) -> PathBuf {
        sibling(&self.wav, &self.id, "txt")
    }
    pub fn done_path(&self) -> PathBuf {
        sibling(&self.wav, &self.id, "done.wav")
    }
    pub fn quarantine_path(&self) -> PathBuf {
        sibling(&self.wav, &self.id, "quarantine")
    }
    /// Aufnahme in Quarantäne ohne Markierung: der Name selbst schließt sie vom automatischen Nachholen aus
    pub fn hung_path(&self) -> PathBuf {
        sibling(&self.wav, &self.id, &HUNG_WAV[1..])
    }
}

fn sibling(wav: &Path, id: &str, ext: &str) -> PathBuf {
    wav.parent().unwrap_or_else(|| Path::new(".")).join(format!("{id}.{ext}"))
}

/// Zeitstempel `YYYYMMDD-HHMMSS` in UTC (nur für Dateinamen)
fn utc_stamp(t: SystemTime) -> String {
    let secs = t.duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0) as i64;
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    // Bürgerliches Datum aus Tagen seit 1970 (Howard Hinnant, `civil_from_days`)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!("{y:04}{m:02}{d:02}-{:02}{:02}{:02}", rem / 3600, rem % 3600 / 60, rem % 60)
}

pub struct SafeRecorder {
    id: String,
    part: PathBuf,
    file: Option<File>,
    samples: u64,
    sample_rate: u32,
    sync_every: Duration,
    last_sync: Instant,
    failure: Option<String>,
    /// Vom Aufnehmer als unvollständig markiert (z. B. Mikrofon mitten in der Aufnahme getrennt)
    partial: bool,
    /// Wiederverwendeter Byte-Puffer für PCM-Blöcke (vermeidet Per-Block-Allokationen)
    scratch: Vec<u8>,
}

impl SafeRecorder {
    /// Neue Aufnahme in `dir` (wird mit 0700 angelegt). Die Datei existiert mit gültigem Kopf, bevor das erste Sample kommt.
    pub fn start(dir: &Path, sample_rate: u32) -> Result<Self, RecorderError> {
        ensure_private_dir(dir)?;
        let (id, part, mut file) = loop {
            let id = format!("rec-{}-{}", utc_stamp(SystemTime::now()), short_id());
            let part = dir.join(format!("{id}.wav.part"));
            let file = create_locked(&part)?;
            // ein gleichzeitiges `recover` kann die leere Datei kurz vor der Sperre weggeräumt haben
            if part.exists() {
                break (id, part, file);
            }
        };
        file.write_all(&wav::header(0, sample_rate, 1))?;
        file.sync_all()?;
        sync_dir(dir);
        Ok(Self {
            id,
            part,
            file: Some(file),
            samples: 0,
            sample_rate,
            sync_every: Duration::from_secs(5),
            last_sync: Instant::now(),
            failure: None,
            partial: false,
            scratch: Vec::new(),
        })
    }

    pub fn id(&self) -> &str {
        &self.id
    }

    pub fn part_path(&self) -> &Path {
        &self.part
    }

    pub fn samples(&self) -> u64 {
        self.samples
    }

    pub fn seconds(&self) -> f64 {
        self.samples as f64 / self.sample_rate.max(1) as f64
    }

    /// Warum sich die Aufnahme nicht weiter speichern ließ
    pub fn failure(&self) -> Option<&str> {
        self.failure.as_deref()
    }

    /// Aufnahme als Teilaufnahme markieren (`-teil` im endgültigen Namen), auch wenn kein Schreibfehler vorlag
    pub fn mark_partial(&mut self) {
        self.partial = true;
    }

    /// Wie oft die Platte zusätzlich zum Block-Schreiben zum Sichern gezwungen wird (Standard 5 s, wie Tell macOS)
    pub fn set_sync_interval(&mut self, every: Duration) {
        self.sync_every = every;
    }

    /// Einen PCM-Block sofort auf die Platte schreiben und die Länge im Kopf nachziehen. Kommt vom Audio-Puffer (nicht vom
    /// Echtzeit-Thread des Treibers): dieser Aufruf blockiert kurz auf dem Dateisystem. Nach einem Fehler ist alles bis dahin
    /// gesichert, die Aufnahme gilt als Teilaufnahme und gehört beendet.
    pub fn write_block(&mut self, pcm: &[i16]) -> Result<(), RecorderError> {
        self.append(pcm).inspect_err(|e| {
            self.failure = Some(e.to_string());
            let file = self.file.as_mut().expect("append hat sie gerade benutzt");
            if let Ok(m) = file.metadata() {
                self.samples = m.len().saturating_sub(wav::HEADER_LEN) / 2;
                let _ = file.set_len(wav::HEADER_LEN + self.samples * 2);
            }
        })?;
        Ok(())
    }

    fn append(&mut self, pcm: &[i16]) -> io::Result<()> {
        let file = self.file.as_mut().expect("Aufnahme ist schon beendet");
        if pcm.is_empty() {
            return Ok(());
        }
        self.scratch.clear();
        self.scratch.reserve(pcm.len() * 2);
        for s in pcm {
            self.scratch.extend_from_slice(&s.to_le_bytes());
        }
        let offset = wav::HEADER_LEN + self.samples * 2;
        let new_samples = self.samples + pcm.len() as u64;
        wav::write_all_at(file, &self.scratch, offset)?;
        // Erst nach Daten UND Kopf zählen; scheitert der Kopf, stellt `write_block` die Länge aus der Dateigröße neu fest
        // (genau einmal, keine doppelte Sample-Zählung).
        wav::write_header(file, new_samples * 2, self.sample_rate, 1)?;
        self.samples = new_samples;
        if self.last_sync.elapsed() >= self.sync_every {
            file.sync_data()?;
            self.last_sync = Instant::now();
        }
        Ok(())
    }

    /// Jetzt auf die Platte zwingen (z. B. beim Loslassen der Taste)
    pub fn flush(&mut self) -> Result<(), RecorderError> {
        if let Some(f) = self.file.as_mut() {
            f.sync_data()?;
            self.last_sync = Instant::now();
        }
        Ok(())
    }

    /// Aufnahme abschließen: Kopf setzen, sichern, `.wav.part` → `.wav`. Ab jetzt kann transkribiert werden.
    /// Auch eine Teilaufnahme wird erst umbenannt, wenn Kopf und Daten sicher stehen; sonst bleibt `.wav.part` für `recover`.
    pub fn finish(mut self) -> Result<Recording, RecorderError> {
        let mut file = self.file.take().expect("Aufnahme ist schon beendet");
        wav::write_header(&mut file, self.samples * 2, self.sample_rate, 1)?;
        file.sync_all()?;
        if self.failure.is_some() || self.partial {
            self.id += PARTIAL;
        }
        let wav_path = self.part.with_file_name(format!("{}.wav", self.id));
        fs::rename(&self.part, &wav_path)?;
        drop(file); // die Sperre fällt erst, wenn `recover` nichts mehr zu tun fände
        set_mode(&wav_path, 0o600);
        if let Some(dir) = wav_path.parent() {
            sync_dir(dir);
        }
        Ok(Recording { id: self.id.clone(), wav: wav_path, samples: self.samples, sample_rate: self.sample_rate })
    }

    /// Abbruch beendet die Zustellung. Längere Aufnahmen bleiben nur zum manuellen Nachholen.
    pub fn abort(mut self) -> Result<Option<Recording>, RecorderError> {
        if self.samples == 0 || (self.seconds() <= 3.0 && self.failure.is_none() && !self.partial) {
            self.discard();
            return Ok(None);
        }
        // Auch wenn das Abschließen scheitert, erkennt recover den Abbruch am Dateinamen.
        let id = format!("{}-aborted", self.id);
        let part = self.part.with_file_name(format!("{id}.wav.part"));
        if let Err(renaming) = fs::rename(&self.part, &part) {
            return self.abort_in_place(renaming);
        }
        (self.id, self.part) = (id, part);
        self.finish().map(Some)
    }

    /// Der Name lässt sich nicht ändern: Dann hält die Markierung `<id>.quarantine` die Aufnahme vom automatischen Nachholen ab.
    /// Ohne sie käme der abgebrochene Text beim nächsten Start doch noch an.
    fn abort_in_place(mut self, renaming: io::Error) -> Result<Option<Recording>, RecorderError> {
        // Die Markierung gilt für genau diese ID: kein `-teil` mehr anhängen
        (self.failure, self.partial) = (None, false);
        let marker = sibling(&self.part, &self.id, "quarantine");
        if write_atomic(&marker, b"abgebrochen").is_ok() {
            return self.finish().map(Some);
        }
        // Kein Platz für die Markierung: derselbe Ausweg wie bei einer hängenden Erkennung
        let hung = sibling(&self.part, &self.id, &HUNG_WAV[1..]);
        wav::write_header(self.file.as_mut().expect("Aufnahme ist schon beendet"), self.samples * 2, self.sample_rate, 1)?;
        fs::rename(&self.part, &hung).map_err(|_| renaming)?;
        self.file.take();
        Ok(Some(Recording { id: self.id.clone(), wav: hung, samples: self.samples, sample_rate: self.sample_rate }))
    }

    /// Verwerfen (z. B. Esc nach höchstens 3 s): Datei löschen
    pub fn discard(mut self) {
        let _ = fs::remove_file(&self.part);
        self.file.take();
    }
}

impl Drop for SafeRecorder {
    /// Ohne `finish` (Absturz, Panic, vergessen) bleibt `.wav.part` mit gültigem Kopf liegen; `recover()` findet sie.
    fn drop(&mut self) {
        if let Some(f) = self.file.as_mut() {
            let _ = wav::write_header(f, self.samples * 2, self.sample_rate, 1);
            let _ = f.sync_data();
            let _ = f.unlock(); // auch wenn ein gerade gestarteter Prozess die Datei noch kurz erbt
        }
    }
}

/// Neue Aufnahmedatei, bis zum Schließen exklusiv gesperrt. Scheitert die Sperre, wird nicht ungesperrt aufgenommen.
#[cfg(unix)]
fn create_locked(path: &Path) -> io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    let f = OpenOptions::new().read(true).write(true).create_new(true).mode(0o600).open(path)?;
    if let Err(e) = f.lock() {
        drop(f);
        let _ = fs::remove_file(path);
        return Err(e);
    }
    Ok(f)
}

/// Liegengebliebene Aufnahme sperren; `None`, solange jemand sie schreibt oder schon rettet
#[cfg(unix)]
fn lock_abandoned(path: &Path) -> Option<File> {
    let f = OpenOptions::new().read(true).write(true).open(path).ok()?;
    f.try_lock().ok()?;
    path.exists().then_some(f) // zwischen Öffnen und Sperren fertig geworden
}

/// Windows kann das ohne Sperre: wer die Datei offen hat, lässt andere lesen und umbenennen, aber nicht schreiben
#[cfg(windows)]
fn unshared() -> OpenOptions {
    use std::os::windows::fs::OpenOptionsExt;
    let mut o = OpenOptions::new();
    o.read(true).write(true).share_mode(0x1 | 0x4); // FILE_SHARE_READ | FILE_SHARE_DELETE
    o
}

#[cfg(windows)]
fn create_locked(path: &Path) -> io::Result<File> {
    unshared().create_new(true).open(path)
}

#[cfg(windows)]
fn lock_abandoned(path: &Path) -> Option<File> {
    unshared().open(path).ok()
}

/// Verzeichniseintrag sichern (damit die neue Datei einen Absturz überlebt); unter Windows nicht nötig/möglich
fn sync_dir(dir: &Path) {
    #[cfg(unix)]
    if let Ok(d) = File::open(dir) {
        let _ = d.sync_all();
    }
    #[cfg(not(unix))]
    let _ = dir;
}

// MARK: Sitzungen

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionState {
    /// Audio gesichert, noch kein Text (Erkennung steht aus oder ist fehlgeschlagen)
    Recorded,
    /// Text gespeichert, aber nicht eingefügt
    Transcribed,
    Delivered,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PendingSession {
    pub id: String,
    pub state: SessionState,
    pub wav: PathBuf,
    pub seconds: f64,
    /// gespeicherter Text (`<id>.txt`), falls vorhanden
    pub text: Option<String>,
    /// bricht mittendrin ab, weil sie sich nicht weiter speichern ließ
    pub partial: bool,
    /// die Erkennung hing an ihr: nie automatisch wiederholen
    pub quarantined: bool,
    /// erkannt, aber in einer Schrift, die keine gewählte Sprache benutzt: nur auf ausdrücklichen Wunsch wiederholen
    pub not_understood: bool,
}

impl PendingSession {
    pub fn is_aborted(&self) -> bool {
        self.id.contains("-aborted")
    }

    /// Endgültig gescheitert oder abgebrochen: Von selbst kommt kein Text mehr, der Nutzer darf sie löschen
    pub fn deletable(&self) -> bool {
        self.quarantined || self.not_understood || self.is_aborted()
    }

    pub fn auto_recover(&self) -> bool {
        self.state == SessionState::Recorded && !self.quarantined && !self.not_understood && !self.is_aborted()
    }
}

/// Darf das wörtlich Erkannte (`<id>.raw.txt`) auf die Platte?
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RawText {
    Keep,
    /// Inkognito: auf keinem Weg schreiben, auch nicht kurz
    Never,
}

impl RawText {
    fn save(self, rec: &Recording, raw: &str) -> io::Result<()> {
        match self {
            RawText::Keep => write_atomic(&rec.raw_text_path(), raw.as_bytes()),
            RawText::Never => Ok(()),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum DeliverError {
    #[error("Erkennung fehlgeschlagen ({source}); Audio bleibt unter {wav} gesichert")]
    Asr { wav: PathBuf, #[source] source: AsrError },
    #[error("nichts erkannt; Audio bleibt unter {wav} gesichert")]
    NothingRecognized { wav: PathBuf },
    /// Fremde Schrift (`AsrOutcome`): nichts einfügen. Audio und das Erkannte (`<id>.raw.txt`, nur mit `RawText::Keep`) bleiben.
    #[error("nicht verstanden: {reason}; Audio bleibt unter {wav} gesichert")]
    NotUnderstood { wav: PathBuf, reason: String },
    #[error("Text konnte nicht gespeichert werden ({source}); Audio bleibt unter {wav} gesichert")]
    Persist { wav: PathBuf, #[source] source: io::Error },
    #[error("Einfügen fehlgeschlagen ({source}); Text bleibt unter {txt} gespeichert")]
    Inject { wav: PathBuf, txt: PathBuf, text: String, #[source] source: InjectError },
    /// Die Erkennung hing, und die Aufnahme ließ sich weder markieren noch umbenennen: ein Neustart würde sie wieder anstoßen
    #[error("Erkennung hing ({why}), und die Aufnahme ließ sich nicht zurückstellen ({source}). Speicher voll? Audio bleibt unter {wav} gesichert")]
    Stuck { wav: PathBuf, why: String, #[source] source: io::Error },
    #[error("Dateifehler: {0}")]
    Io(#[from] io::Error),
}

impl DeliverError {
    /// Audio liegt in jedem Fehlerfall noch da; der Text nur, wenn er schon persistiert wurde
    pub fn text_saved(&self) -> bool {
        matches!(self, DeliverError::Inject { .. })
    }

    /// Die Erkennung hing: die Engine gehört ersetzt
    pub fn hung(&self) -> bool {
        matches!(self, DeliverError::Asr { source: AsrError::Hung(_), .. } | DeliverError::Stuck { .. })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Delivered {
    pub id: String,
    pub raw: String,
    pub text: String,
    pub done_wav: PathBuf,
}

/// Ergebnis von `catch_up` je Aufnahme
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct CaughtUp {
    pub id: String,
    pub text: Option<String>,
    pub error: Option<String>,
    /// hing und ließ sich nicht zurückstellen (`DeliverError::Stuck`)
    #[serde(skip)]
    pub stuck: bool,
}

struct PruneState {
    deliveries: usize,
    last: SystemTime,
}

pub struct RecordingStore {
    dir: PathBuf,
    prune: Mutex<PruneState>,
}

impl RecordingStore {
    pub fn new(dir: impl Into<PathBuf>) -> Self {
        Self { dir: dir.into(), prune: Mutex::new(PruneState { deliveries: 0, last: SystemTime::now() }) }
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn start(&self, sample_rate: u32) -> Result<SafeRecorder, RecorderError> {
        SafeRecorder::start(&self.dir, sample_rate)
    }

    /// Nach einem Absturz (laufende Aufnahmen bleiben unberührt): liegengebliebene `.wav.part` fertigstellen (Kopf aus der Dateigröße), leere löschen. Gibt alle
    /// noch nicht zugestellten Sitzungen zurück (frisch gerettete und ältere), neueste zuerst.
    pub fn recover(&self) -> io::Result<Vec<PendingSession>> {
        let Ok(entries) = fs::read_dir(&self.dir) else { return Ok(vec![]) };
        for e in entries.flatten() {
            let path = e.path();
            let name = e.file_name().to_string_lossy().to_string();
            if !name.ends_with(".wav.part") {
                continue;
            }
            let Some(mut file) = lock_abandoned(&path) else { continue };
            // Weniger als `MIN_RECOVER_SAMPLES` (0,1 s) ist kein Wort: wegräumen, nicht erkennen. onnxruntime bricht bei so kurzem
            // Audio mit `Ort::Exception` ab (SIGABRT), und systemd startete den Dienst an derselben Datei endlos neu.
            if file.metadata()?.len() < wav::HEADER_LEN + MIN_RECOVER_SAMPLES * 2 {
                let _ = fs::remove_file(&path);
                continue;
            }
            // Die Rate aus dem Kopf gilt weiter, 16 kHz nur, wenn dort keine brauchbare steht
            wav::repair(&mut file, 16_000)?;
            let mut target = path.with_extension("");
            if target.exists() {
                target = self.dir.join(format!("{}-r{}.wav", name.trim_end_matches(".wav.part"), short_id()));
            }
            fs::rename(&path, &target)?;
            set_mode(&target, 0o600);
        }
        self.prune_done(SystemTime::now());
        Ok(self.pending())
    }

    /// Zugestellte Aufnahmen (`.done.wav`) aufräumen: die neuesten `KEEP_DONE` bleiben, sofern sie jünger als `MAX_DONE_AGE`
    /// sind. Alter = letzte Änderung der Datei (Ende der Aufnahme). Text und offene Aufnahmen bleiben unberührt. Gibt die
    /// gelöschten Dateien zurück.
    pub fn prune_done(&self, now: SystemTime) -> Vec<PathBuf> {
        let Ok(entries) = fs::read_dir(&self.dir) else { return vec![] };
        let mut done: Vec<(String, PathBuf, Option<SystemTime>)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().to_string();
                (name.starts_with("rec-") && name.ends_with(".done.wav")).then(|| (name, e.path(), e.metadata().and_then(|m| m.modified()).ok()))
            })
            .collect();
        done.sort_by(|a, b| b.0.cmp(&a.0)); // Name = Zeitstempel: neueste zuerst
        let mut removed = Vec::new();
        for (i, (_, path, modified)) in done.into_iter().enumerate() {
            let too_old = modified.and_then(|m| now.duration_since(m).ok()).is_some_and(|age| age > MAX_DONE_AGE);
            if (i >= KEEP_DONE || too_old) && fs::remove_file(&path).is_ok() {
                removed.push(path);
            }
        }
        removed
    }

    /// Nicht zugestellte Sitzungen (Audio gesichert, noch nicht eingefügt), neueste zuerst
    pub fn pending(&self) -> Vec<PendingSession> {
        let mut out = Vec::new();
        let Ok(entries) = fs::read_dir(&self.dir) else { return out };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            if !name.ends_with(".wav") || name.ends_with(".done.wav") || !e.file_type().is_ok_and(|t| t.is_file()) {
                continue;
            }
            let hung = name.ends_with(HUNG_WAV);
            let id = name.strip_suffix(if hung { HUNG_WAV } else { ".wav" }).unwrap_or(&name).to_string();
            let wav_path = e.path();
            let txt = wav_path.with_file_name(format!("{id}.txt"));
            let text = fs::read_to_string(&txt).ok();
            // Rohtext ohne fertigen Text schreibt nur `text_of` bei fremder Schrift
            let raw = wav_path.with_file_name(format!("{id}.raw.txt"));
            let not_understood = text.is_none() && fs::read_to_string(raw).is_ok_and(|t| !t.trim().is_empty());
            let info = wav::read_info(&wav_path).ok().flatten();
            let size = e.metadata().map(|m| m.len()).unwrap_or(0);
            let rate = info.map(|i| i.sample_rate).unwrap_or(16_000).max(1);
            out.push(PendingSession {
                partial: id.ends_with(PARTIAL),
                quarantined: hung || wav_path.with_file_name(format!("{id}.quarantine")).is_file(),
                not_understood,
                id,
                state: if text.is_some() { SessionState::Transcribed } else { SessionState::Recorded },
                wav: wav_path,
                seconds: (size.saturating_sub(wav::HEADER_LEN) / 2) as f64 / rate as f64,
                text,
            });
        }
        out.sort_by(|a, b| b.id.cmp(&a.id));
        out
    }

    /// Eine gesicherte Sitzung aus der Liste als `Recording` öffnen
    pub fn open(&self, p: &PendingSession) -> io::Result<Recording> {
        let info = wav::read_info(&p.wav)?;
        let rate = info.map(|i| i.sample_rate).unwrap_or(16_000);
        let samples = (fs::metadata(&p.wav)?.len().saturating_sub(wav::HEADER_LEN)) / 2;
        Ok(Recording { id: p.id.clone(), wav: p.wav.clone(), samples, sample_rate: rate })
    }

    /// Der ganze Weg nach der Aufnahme: erkennen → nachbearbeiten → **Text speichern** → einfügen → als zugestellt markieren.
    /// Jeder Fehler endet mit wiederherstellbarem Audio (und Text, sobald er existiert), nie mit einer bloßen Fehlermeldung.
    /// Liegt der Text schon (`<id>.txt`, Einfügen scheiterte früher), wird er erneut eingefügt, ohne neu zu erkennen.
    pub fn deliver(
        &self,
        rec: &Recording,
        asr: &dyn AsrEngine,
        post: &dyn Fn(&str) -> String,
        injector: &dyn TextInjector,
    ) -> Result<Delivered, DeliverError> {
        self.deliver_as(rec, asr, post, injector, RawText::Keep)
    }

    /// Wie `deliver`; `raw_text` sagt, ob der Rohtext auf die Platte darf (Inkognito: nie).
    pub fn deliver_as(
        &self,
        rec: &Recording,
        asr: &dyn AsrEngine,
        post: &dyn Fn(&str) -> String,
        injector: &dyn TextInjector,
        raw_text: RawText,
    ) -> Result<Delivered, DeliverError> {
        let (raw, text, raw_needs_save) = self.text_of(rec, asr, post, raw_text)?;
        // Vor `inject` liegt nur `<id>.txt` atomar auf der Platte (ein Schreibvorgang). Der Rohtext für Diagnose/Verlauf
        // folgt danach – auch im Fehlerpfad, damit er nie verloren geht.
        if let Err(source) = injector.insert(&text) {
            if raw_needs_save {
                let _ = raw_text.save(rec, &raw);
            }
            return Err(DeliverError::Inject { wav: rec.wav.clone(), txt: rec.text_path(), text, source });
        }
        if raw_needs_save {
            let _ = raw_text.save(rec, &raw);
        }
        let done_wav = self.mark_done(rec)?;
        Ok(Delivered { id: rec.id.clone(), raw, text, done_wav })
    }

    /// Erkennen und den Text sichern, ohne einzufügen (Rückstand beim Start, `tell recover --transcribe`). Die Aufnahme bleibt
    /// offen; liegt ihr Text schon, wird nicht neu erkannt. Gibt den Text zurück.
    pub fn transcribe_only(&self, rec: &Recording, asr: &dyn AsrEngine, post: &dyn Fn(&str) -> String) -> Result<String, DeliverError> {
        self.transcribe_only_as(rec, asr, post, RawText::Keep)
    }

    /// Wie `transcribe_only`; `raw_text` sagt, ob der Rohtext auf die Platte darf (Inkognito: nie).
    pub fn transcribe_only_as(&self, rec: &Recording, asr: &dyn AsrEngine, post: &dyn Fn(&str) -> String, raw_text: RawText) -> Result<String, DeliverError> {
        let (raw, text, raw_needs_save) = self.text_of(rec, asr, post, raw_text)?;
        if raw_needs_save {
            raw_text.save(rec, &raw).map_err(|source| DeliverError::Persist { wav: rec.wav.clone(), source })?;
        }
        Ok(text)
    }

    /// Offene Aufnahmen nachholen, älteste zuerst und Aufnahmen in Quarantäne zuletzt: erkennen und Text sichern, nie einfügen.
    /// `only`: nur diese IDs (Rückstand beim Start). Mit `mark_done` gelten sie danach als erledigt (`tell recover --transcribe`,
    /// wie „Offene Diktate nachholen“ unter Windows); ohne bleiben sie mit Text in `tell recover` stehen. Scheitert eine, bleibt
    /// sie offen und die nächste kommt dran. Hängt die Erkennung (`asr` mit `Watchdog`), kommt die Aufnahme in Quarantäne und das
    /// Nachholen endet: dieselbe Engine rechnet noch, der Rest wartet auf eine frische.
    pub fn catch_up(&self, asr: &dyn AsrEngine, post: &dyn Fn(&str) -> String, mark_done: bool, only: Option<&[String]>) -> Vec<CaughtUp> {
        self.catch_up_for(asr, &|_, raw| post(raw), mark_done, only)
    }

    /// Wie `catch_up`, reicht aber zusätzlich die Aufnahme-ID an `post` weiter (für App-Profile aus `<id>.meta.json`).
    pub fn catch_up_for(&self, asr: &dyn AsrEngine, post: &dyn Fn(&str, &str) -> String, mark_done: bool, only: Option<&[String]>) -> Vec<CaughtUp> {
        let pending = self.recover().unwrap_or_else(|_| self.pending());
        let mut todo: Vec<&PendingSession> = pending.iter().rev().filter(|p| only.is_none_or(|ids| ids.contains(&p.id))).collect();
        todo.sort_by_key(|p| p.quarantined); // stabil: innerhalb beider Gruppen bleibt „älteste zuerst“
        let mut out = Vec::new();
        for p in todo {
            let result = self.open(p).map_err(DeliverError::Io).and_then(|rec| {
                let text = self.transcribe_only(&rec, asr, &|raw| post(&rec.id, raw))?;
                if mark_done {
                    self.mark_done(&rec)?;
                }
                Ok(text)
            });
            let hung = result.as_ref().is_err_and(DeliverError::hung);
            out.push(match result {
                Ok(text) => CaughtUp { id: p.id.clone(), text: Some(text), error: None, stuck: false },
                Err(e) => CaughtUp { id: p.id.clone(), text: None, stuck: matches!(e, DeliverError::Stuck { .. }), error: Some(e.to_string()) },
            });
            if hung {
                break;
            }
        }
        out
    }

    /// (ID, Rohtext, eingefügter Text) eines Diktats für `tell correct`; ohne `id` das zuletzt zugestellte mit Text
    pub fn dictation_text(&self, id: Option<&str>) -> Option<(String, String, String)> {
        let read = |id: &str| {
            let text = fs::read_to_string(self.dir.join(format!("{id}.txt"))).ok().filter(|t| !t.trim().is_empty())?;
            Some((id.to_string(), fs::read_to_string(self.dir.join(format!("{id}.raw.txt"))).unwrap_or_default(), text))
        };
        if let Some(id) = id {
            return (!id.contains(['/', '\\']) && !id.starts_with('.')).then(|| read(id)).flatten();
        }
        // Jedes gespeicherte Diktat zählt: zugestellt, gescheitert, Teilaufnahme oder noch offen — der Text liegt
        // bereits vor dem Einfügen atomar in `<id>.txt`.
        let mut ids: Vec<String> = fs::read_dir(&self.dir)
            .ok()?
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().to_string();
                if !name.ends_with(".txt") || name.ends_with(".raw.txt") {
                    return None;
                }
                let id = name.strip_suffix(".txt")?.to_string();
                id.starts_with("rec-").then_some(id)
            })
            .collect();
        ids.sort();
        ids.iter().rev().find_map(|id| read(id))
    }

    /// Als zugestellt markieren (`.done.wav`); alte zugestellte Aufnahmen werden gebündelt (nicht bei jedem Erfolg über
    /// tausende Dateien) aufgeräumt.
    pub fn mark_done(&self, rec: &Recording) -> io::Result<PathBuf> {
        let done = rec.done_path();
        fs::rename(&rec.wav, &done)?;
        let _ = fs::remove_file(rec.quarantine_path());
        let now = SystemTime::now();
        let due = {
            let mut st = self.prune.lock().unwrap_or_else(|p| p.into_inner());
            st.deliveries += 1;
            let due = st.deliveries >= PRUNE_EVERY || now.duration_since(st.last).is_ok_and(|age| age >= PRUNE_INTERVAL);
            if due {
                st.deliveries = 0;
                st.last = now;
            }
            due
        };
        if due {
            self.prune_done(now);
        }
        Ok(done)
    }

    /// (Rohtext, finaler Text, Rohtext noch zu sichern): gespeicherter Text, sonst erkennen, nachbearbeiten und
    /// **vor** allem anderen den finalen Text speichern.
    fn text_of(&self, rec: &Recording, asr: &dyn AsrEngine, post: &dyn Fn(&str) -> String, raw_text: RawText) -> Result<(String, String, bool), DeliverError> {
        let txt = rec.text_path();
        if let Ok(saved) = fs::read_to_string(&txt) {
            if !saved.trim().is_empty() {
                return Ok((fs::read_to_string(rec.raw_text_path()).unwrap_or_default(), saved, false));
            }
        }
        // Direktweg ohne erneutes Einlesen der WAV-Datei, wenn `Early`/`Continued` das noch unerkannte Rest-Audio
        // lückenlos im Speicher hält (die WAV ist bereits abgeschlossen auf Platte). Sonst klassisch von Platte laden.
        let decoded = match asr.transcribe_in_memory(rec.samples, rec.sample_rate) {
            Some(result) => result,
            None => {
                // 16-Bit-Kopie vor der Erkennung freigeben: bei 20 Minuten sind das 38 MB, die sonst bis zum Ende liegen blieben
                let pcm = wav::read_f32(&rec.wav)?;
                crate::asr::transcribe_long(asr, &pcm.samples, pcm.sample_rate)
            }
        };
        let raw = match decoded {
            Ok(raw) => raw,
            // Auch ein Teiltext mit fremder Schrift ist nicht verstanden: gleicher Weg wie unten
            Err(AsrError::Incomplete { text, .. }) if asr.languages().foreign_script(&text).is_some() => text,
            Err(source) => {
                let mut wav = rec.wav.clone();
                if let AsrError::Hung(why) = &source {
                    // nie automatisch wiederholen: jeder Neustart hinge sonst wieder an derselben Aufnahme
                    match quarantine(rec, why, write_atomic) {
                        Ok(at) => wav = at,
                        Err(source) => return Err(DeliverError::Stuck { wav, why: why.clone(), source }),
                    }
                }
                return Err(DeliverError::Asr { wav, source });
            }
        };
        // `post` und die Meldung für leeren Text bleiben, wie sie sind: hier zählt nur die fremde Schrift
        let outcome = AsrOutcome::judge(Ok(&raw), &asr.languages(), || false);
        if outcome.status == AsrStatus::NotUnderstood {
            let _ = raw_text.save(rec, &raw);
            return Err(DeliverError::NotUnderstood { wav: rec.wav.clone(), reason: outcome.reason.unwrap_or_default() });
        }
        let text = post(&outcome.text);
        if text.trim().is_empty() {
            return Err(DeliverError::NothingRecognized { wav: rec.wav.clone() });
        }
        // Einziger synchroner Schreibvorgang vor dem Einfügen: der finale Text. Der Rohtext folgt im Aufrufer danach.
        write_atomic(&txt, text.as_bytes()).map_err(|source| DeliverError::Persist { wav: rec.wav.clone(), source })?;
        let _ = fs::remove_file(rec.quarantine_path());
        Ok((raw, text, true))
    }
}

/// Aufnahme vom automatischen Nachholen ausnehmen: Markierung `<id>.quarantine` (`mark`), und geht die nicht (Platte voll),
/// die WAV in `<id>.hang.wav` umbenennen, was keinen neuen Block braucht. Gibt zurück, wo das Audio jetzt liegt; erst wenn
/// auch das Umbenennen scheitert, kommt der Fehler zurück.
fn quarantine(rec: &Recording, why: &str, mark: impl FnOnce(&Path, &[u8]) -> io::Result<()>) -> io::Result<PathBuf> {
    let Err(marker) = mark(&rec.quarantine_path(), why.as_bytes()) else { return Ok(rec.wav.clone()) };
    let hung = rec.hung_path();
    fs::rename(&rec.wav, &hung).map_err(|e| io::Error::new(e.kind(), format!("Markierung: {marker}; Umbenennen: {e}")))?;
    Ok(hung)
}
