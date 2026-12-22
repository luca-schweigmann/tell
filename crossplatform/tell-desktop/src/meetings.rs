//! Local meeting metadata and durable dual-track recording. No network access.
use chrono::{Local, TimeZone, Utc};
use tell_core::{meeting::{Lifecycle, Phase}, webhooks::{meeting_event, MeetingEvent}};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
        mpsc, Arc, Mutex, PoisonError,
    },
    thread,
    time::{Duration, Instant},
};
use tell_core::{
    asr::{transcribe_long, SharedEngine, MIN_DECODE_SAMPLES},
    fsutil::{ensure_private_dir, uuid_v4, write_atomic},
    recorder::{RecordingStore, SafeRecorder},
    wav,
};

pub use crate::meeting_synthesis::{
    EnrichedNote, EvidenceItem, EvidenceKind, EvidenceRef, MeetingSynthesis, MissedPoint, NoteLine, TodoItem,
};

pub const SAMPLE_RATE: u32 = 16_000;
const CHUNK: usize = 30 * SAMPLE_RATE as usize;
pub type Result<T> = std::result::Result<T, MeetingError>;

#[derive(Debug, thiserror::Error)]
pub enum MeetingError {
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    Recorder(#[from] tell_core::recorder::RecorderError),
    #[error(transparent)]
    Asr(#[from] tell_core::asr::AsrError),
    #[error("Ungültige Meeting-ID oder Metadaten")]
    Invalid,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MeetingPrivacy {
    Standard,
    Local,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Speaker {
    Du,
    Gegenüber,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeetingSegment {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub segment_id: Option<String>,
    pub ts_sec: f64,
    pub speaker: Speaker,
    pub text: String,
    #[serde(default)]
    pub end_sec: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) wire_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) wire_speaker: Option<String>,
}

impl MeetingSegment {
    pub fn new(ts_sec: f64, end_sec: f64, speaker: Speaker, text: String) -> Self {
        Self {
            ts_sec,
            end_sec: Some(end_sec),
            speaker,
            text,
            segment_id: None,
            wire_index: None,
            wire_speaker: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConsentChannel {
    Verbal,
    Chat,
    Invitation,
}

impl ConsentChannel {
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "verbal" => Some(Self::Verbal),
            "chat" => Some(Self::Chat),
            "invitation" => Some(Self::Invitation),
            _ => None,
        }
    }
}

/// Was von einem Meeting bleibt. Standard ist „Nur Text“: Audio lebt nur im RAM und verschwindet nach jedem Stück.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum RecordingMode {
    #[default]
    #[serde(rename = "text")]
    MemoryOnlyTranscript,
    #[serde(rename = "audio")]
    LocalAudio,
}

impl RecordingMode {
    pub fn keeps_audio(self) -> bool {
        self == Self::LocalAudio
    }
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "text" => Some(Self::MemoryOnlyTranscript),
            "audio" => Some(Self::LocalAudio),
            _ => None,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            Self::MemoryOnlyTranscript => "text",
            Self::LocalAudio => "audio",
        }
    }
    pub fn label(self) -> &'static str {
        match self {
            Self::MemoryOnlyTranscript => "Nur Text (RAM)",
            Self::LocalAudio => "Mit lokalem Audio",
        }
    }
}

/// Meetings vor dem Nur-Text-Modus haben immer WAV-Dateien geschrieben.
fn legacy_recording_mode() -> RecordingMode {
    RecordingMode::LocalAudio
}

/// Hinweis an alle im Gespräch vor dem Start (§ 201 StGB), eine Quelle für Oberfläche und Call-Kapsel.
pub fn consent_notice(mode: RecordingMode, privacy: MeetingPrivacy) -> String {
    let local = match privacy {
        MeetingPrivacy::Local => "Alles bleibt auf meinem Rechner, nichts geht in eine Cloud.",
        MeetingPrivacy::Standard => "Die Mitschrift entsteht lokal auf meinem Rechner.",
    };
    match mode {
        RecordingMode::MemoryOnlyTranscript => format!(
            "Kurzer Hinweis: Ich schreibe mit einem lokalen Tool mit. Es wird kein Audio gespeichert, nur Text. {local} Ist das ok für dich?"
        ),
        RecordingMode::LocalAudio => format!(
            "Kurzer Hinweis: Ich würde das Gespräch gern mit einem lokalen Tool aufnehmen und mitschreiben. {local} Die Tonaufnahme bleibt auf meinem Rechner, bis ich das Meeting lösche. Ist das ok für dich?"
        ),
    }
}

/// Bis zu dieser Probe (16 kHz) hat die Live-Erkennung jede Spur schon verarbeitet.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct LiveCheckpoint {
    pub mic: u64,
    pub system: u64,
}

impl LiveCheckpoint {
    fn is_zero(&self) -> bool {
        self.mic == 0 && self.system == 0
    }
}

/// The caller must obtain explicit participant consent before creating a recording session.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RecordingConsent {
    pub given_at: f64,
    pub by: ConsentChannel,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeetingMarker {
    pub ts_sec: f64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Meeting {
    #[serde(flatten)]
    pub metadata: tell_core::connections::MeetingMetadata,
    pub id: String,
    pub title: String,
    pub started: f64,
    pub privacy: MeetingPrivacy,
    #[serde(default)]
    pub duration_sec: f64,
    #[serde(default)]
    pub segments: Vec<MeetingSegment>,
    #[serde(default)]
    pub markers: Vec<MeetingMarker>,
    #[serde(default)]
    pub finished: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lifecycle: Option<Lifecycle>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pending_notices: Vec<Lifecycle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_warning: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub consent: Option<RecordingConsent>,
    #[serde(default = "legacy_recording_mode")]
    pub recording_mode: RecordingMode,
    #[serde(default, skip_serializing_if = "LiveCheckpoint::is_zero")]
    pub live_through: LiveCheckpoint,
    // Preserve wire profile for imported standard meetings (privat or genai).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) sync_profile: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) sync_meta: Option<String>,
    /// Getippte Notizzeilen mit festem Zeitanker (ältere `meeting.json` ohne Feld: leer)
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub notes: Vec<NoteLine>,
    /// Belegte Notizen (Ergänzt, Beschluss, To-dos, Nicht notiert), lokal erzeugt
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub synthesis: Option<MeetingSynthesis>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeetingSummary {
    pub id: String,
    pub title: String,
    pub started: f64,
    pub privacy: MeetingPrivacy,
    pub duration_sec: f64,
    pub finished: bool,
}

impl From<&Meeting> for MeetingSummary {
    fn from(m: &Meeting) -> Self {
        Self {
            id: m.id.clone(),
            title: m.title.clone(),
            started: m.started,
            privacy: m.privacy,
            duration_sec: m.duration_sec,
            finished: m.finished,
        }
    }
}

impl Meeting {
    pub fn new(privacy: MeetingPrivacy, started: f64) -> Self {
        Self {
            id: uuid_v4(),
            title: auto_title(started, ""),
            started,
            privacy,
            duration_sec: 0.,
            segments: vec![],
            markers: vec![],
            finished: false,
            lifecycle: None,
            pending_notices: vec![],
            capture_warning: None,
            consent: None,
            recording_mode: RecordingMode::default(),
            live_through: LiveCheckpoint::default(),
            metadata: Default::default(),
            sync_profile: None,
            sync_meta: None,
            notes: vec![],
            synthesis: None,
        }
    }

    pub fn exportable(&self) -> bool {
        self.privacy == MeetingPrivacy::Standard &&
            tell_core::meeting::exportable("standard", self.sync_profile.as_deref())
    }

    fn transition(&mut self, phase: Phase) {
        let state = Lifecycle::new(phase, Utc::now().timestamp_millis());
        if state.notice_id.is_some() {
            self.pending_notices.push(state.clone());
        }
        self.lifecycle = Some(state);
    }

    /// Notizzeile anlegen/ändern; der Anker bleibt beim ersten Zeichen (siehe `meeting_synthesis::upsert_note`)
    pub fn upsert_note(&mut self, id: Option<&str>, text: &str, now_sec: f64) -> Option<NoteLine> {
        crate::meeting_synthesis::upsert_note(&mut self.notes, id, text, now_sec)
    }

    /// Belegte, lokale Synthese (kein Netz, also für jedes Profil erlaubt)
    pub fn synthesize(&self) -> MeetingSynthesis {
        crate::meeting_synthesis::synthesize(self)
    }

    pub fn to_markdown(&self) -> String {
        if !self.exportable() { return String::new(); }
        let mut out = format!("# {}\n\n", self.title);
        let mut lines: Vec<_> = self
            .segments
            .iter()
            .map(|s| (s.ts_sec, format!("**{:?}:** {}", s.speaker, s.text)))
            .collect();
        lines.extend(
            self.markers
                .iter()
                .map(|m| (m.ts_sec, format!("**Marker:** {}", m.text))),
        );
        lines.sort_by(|a, b| a.0.total_cmp(&b.0));
        if let Some(s) = &self.synthesis {
            out.push_str(&crate::meeting_synthesis::to_markdown(s));
            out.push_str("\n## Transkript\n\n");
        } else if !self.notes.is_empty() {
            out.push_str("## Notizen\n\n");
            for n in &self.notes {
                let sec = n.anchor_sec.max(0.) as u64;
                out.push_str(&format!("- [{:02}:{:02}] {}\n", sec / 60, sec % 60, n.text));
            }
            out.push_str("\n## Transkript\n\n");
        }
        for (ts, line) in lines {
            let sec = ts.max(0.) as u64;
            out.push_str(&format!("[{:02}:{:02}] {}\n\n", sec / 60, sec % 60, line));
        }
        out
    }
}

pub fn auto_title(started: f64, topic: &str) -> String {
    let line = topic
        .lines()
        .map(str::trim)
        .find(|l| l.chars().filter(|c| c.is_alphanumeric()).count() >= 4);
    if let Some(line) = line {
        return line.chars().take(80).collect();
    }
    let hhmm = Local
        .timestamp_opt(started as i64, 0)
        .single()
        .map(|t| t.format("%H:%M").to_string())
        .unwrap_or_else(|| "00:00".into());
    format!("Meeting {hhmm}")
}

pub(crate) use tell_core::meeting::valid_id;

#[derive(Debug, Clone)]
pub struct MeetingStore {
    home: PathBuf,
    root: PathBuf,
}
impl MeetingStore {
    pub fn new(home: &Path) -> Self {
        Self {
            home: home.to_owned(),
            root: home.join("data/meetings"),
        }
    }
    fn path(&self, id: &str) -> Result<PathBuf> {
        if !valid_id(id) {
            return Err(MeetingError::Invalid);
        }
        Ok(self.root.join(format!("{id}.json")))
    }
    pub fn audio_dir(&self, id: &str) -> Result<PathBuf> {
        self.path(id)?;
        Ok(self.root.join(id))
    }
    // MCP stdio and the desktop can run in separate processes.
    pub(crate) fn write_lock(&self) -> Result<fs::File> {
        ensure_private_dir(&self.root)?;
        let file = fs::OpenOptions::new().create(true).truncate(false).write(true).open(self.root.join(".write.lock"))?;
        file.lock()?;
        Ok(file)
    }

    pub fn save(&self, m: &Meeting) -> Result<()> {
        let _lock = self.write_lock()?;
        self.save_locked(m)
    }

    pub(crate) fn save_locked(&self, m: &Meeting) -> Result<()> {
        let path = self.path(&m.id)?;
        if !m.started.is_finite()
            || !m.duration_sec.is_finite()
            || m.duration_sec < 0.
            || m.segments.iter().any(|s| {
                !s.ts_sec.is_finite()
                    || s.ts_sec < 0.
                    || s.end_sec.is_some_and(|e| !e.is_finite() || e < s.ts_sec)
            })
            || m.markers
                .iter()
                .any(|s| !s.ts_sec.is_finite() || s.ts_sec < 0.)
            || m.notes
                .iter()
                .any(|n| !n.anchor_sec.is_finite() || n.anchor_sec < 0. || !valid_id(&n.id))
        {
            return Err(MeetingError::Invalid);
        }
        // Privacy is chosen before capture and immutable. Standard -> local would not
        // make already-shared copies private, and local -> standard would release protected content.
        if let Some(old) = self.get_optional(&m.id)? {
            if m.privacy != old.privacy
                || (!old.exportable() && m.exportable())
                || (old.finished && !m.markers.starts_with(&old.markers))
            {
                return Err(MeetingError::Invalid);
            }
        }
        ensure_private_dir(&self.root)?;
        write_atomic(&path, &serde_json::to_vec_pretty(m)?)?;
        Ok(())
    }
    pub(crate) fn update(&self, id: &str, change: impl FnOnce(&mut Meeting) -> Result<()>) -> Result<Meeting> {
        let _lock = self.write_lock()?;
        let mut m = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        change(&mut m)?;
        self.save_locked(&m)?;
        Ok(m)
    }

    pub fn acknowledge(&self, id: &str, notice: &str) -> Result<()> {
        let _lock = self.write_lock()?;
        let mut m = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        m.pending_notices.retain(|n| n.notice_id.as_deref() != Some(notice));
        self.save_locked(&m)
    }

    pub fn get_optional(&self, id: &str) -> Result<Option<Meeting>> {
        match fs::read(self.path(id)?) {
            Ok(bytes) => {
                let m: Meeting = serde_json::from_slice(&bytes)?;
                if m.id != id {
                    return Err(MeetingError::Invalid);
                }
                Ok(Some(m))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }
    pub fn list(&self) -> Result<Vec<Meeting>> {
        let entries = match fs::read_dir(&self.root) {
            Ok(e) => e,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(e.into()),
        };
        let mut meetings = vec![];
        for e in entries {
            let p = e?.path();
            if p.extension().is_some_and(|ext| ext == "json") {
                let id = p
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .ok_or(MeetingError::Invalid)?;
                if let Some(m) = self.get_optional(id)? {
                    meetings.push(m);
                }
            }
        }
        meetings.sort_by(|a, b| b.started.total_cmp(&a.started));
        Ok(meetings)
    }
    pub fn summaries(&self) -> Result<Vec<MeetingSummary>> {
        Ok(self.list()?.iter().map(Into::into).collect())
    }
    pub fn exportable(&self) -> Result<Vec<Meeting>> {
        Ok(self
            .list()?
            .into_iter()
            .filter(|m| m.exportable() && m.finished)
            .collect())
    }
    // Only sync may delete standard metadata; audio is deliberately retained.
    pub(crate) fn delete_standard(&self, id: &str) -> Result<()> {
        if self
            .get_optional(id)?
            .is_some_and(|m| m.exportable() && m.finished)
        {
            fs::remove_file(self.path(id)?)?;
        }
        Ok(())
    }

    /// Notizzeile eines gespeicherten (beendeten) Meetings schreiben. Während einer laufenden Aufnahme
    /// `MeetingSession::write_note` nutzen, sonst überschreibt die Sitzung die Änderung.
    pub fn write_note(&self, id: &str, note_id: Option<&str>, text: &str, now_sec: f64) -> Result<Meeting> {
        self.update(id, |meeting| {
            meeting.upsert_note(note_id, text, now_sec);
            Ok(())
        })
    }

    /// Belegte Notizen lokal erzeugen und speichern. Erledigt-Häkchen bestehender To-dos bleiben erhalten.
    pub fn synthesize(&self, id: &str) -> Result<Meeting> {
        self.update(id, |meeting| {
            let mut fresh = meeting.synthesize();
            if let Some(old) = &meeting.synthesis {
                for t in &mut fresh.todos {
                    t.done = old.todos.iter().any(|o| o.done && o.text == t.text);
                }
            }
            meeting.synthesis = Some(fresh);
            Ok(())
        })
    }

    /// Vorschlag eines lokalen Modells übernehmen; unbelegte Aussagen fallen heraus (`enforce_evidence`).
    pub fn store_synthesis(&self, id: &str, candidate: MeetingSynthesis) -> Result<Meeting> {
        self.update(id, |meeting| {
            meeting.synthesis = Some(crate::meeting_synthesis::enforce_evidence(candidate, meeting));
            Ok(())
        })
    }

    /// To-do abhaken oder wieder öffnen
    pub fn set_todo_done(&self, id: &str, index: usize, done: bool) -> Result<Meeting> {
        self.update(id, |meeting| {
            let todo = meeting
                .synthesis
                .as_mut()
                .and_then(|s| s.todos.get_mut(index))
                .ok_or(MeetingError::Invalid)?;
            todo.done = done;
            Ok(())
        })
    }

    /// Explicitly delete a meeting and its local audio files.
    pub fn delete(&self, id: &str) -> Result<bool> {
        let _lock = self.write_lock()?;
        let path = self.path(id)?;
        let existed = match fs::remove_file(&path) {
            Ok(()) => true,
            Err(e) if e.kind() == io::ErrorKind::NotFound => false,
            Err(e) => return Err(e.into()),
        };
        let audio = self.audio_dir(id)?;
        if audio.is_dir() {
            fs::remove_dir_all(&audio)?;
        }
        Ok(existed)
    }

    /// Retry a finished or interrupted capture. Already recognized chunks are stored before the next ASR call.
    pub fn transcribe_saved(&self, id: &str, engine: &SharedEngine) -> Result<Meeting> {
        let mut meeting = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        if !meeting.recording_mode.keeps_audio() {
            // Nur Text: es gibt kein Audio, das sich nachholen ließe.
            return self.failed(id);
        }
        if meeting.finished && (meeting.capture_warning.is_some()
            || !meeting.lifecycle.as_ref().is_some_and(|s| s.phase == Phase::PartialRecovery)) {
            return Ok(meeting);
        }
        meeting.finished = false;
        meeting.transition(Phase::Transcribing);
        self.save(&meeting)?;
        let result = self.transcribe_tracks(meeting, engine);
        if result.is_err() { self.failed(id)?; }
        result
    }

    pub(crate) fn failed(&self, id: &str) -> Result<Meeting> {
        let mut changed = false;
        let m = self.update(id, |m| {
            if !m.finished && !m.lifecycle.as_ref().is_some_and(|s| s.notice_id.is_some()) {
                changed = true;
                m.finished = !m.segments.is_empty();
                if m.title == auto_title(m.started, "") {
                    if let Some(first) = m.segments.first() {
                        m.title = auto_title(m.started, &first.text);
                    }
                }
                m.transition(if m.finished { Phase::PartialRecovery } else { Phase::FailedRetryable });
            }
            Ok(())
        })?;
        if changed {
            meeting_event(&self.home, id, MeetingEvent::Completed);
            meeting_event(&self.home, id, MeetingEvent::Failed);
        }
        Ok(m)
    }

    pub fn recover_interrupted(&self) -> Result<()> {
        for m in self.list()? {
            if m.lifecycle.as_ref().is_some_and(|s| s.notice_id.is_none()) {
                self.failed(&m.id)?;
            }
        }
        Ok(())
    }

    fn transcribe_tracks(&self, mut meeting: Meeting, engine: &SharedEngine) -> Result<Meeting> {
        let dir = self.audio_dir(&meeting.id)?;
        let mut has_audio = false;
        for (track, speaker, live_through) in [
            ("mic", Speaker::Du, meeting.live_through.mic),
            ("system", Speaker::Gegenüber, meeting.live_through.system),
        ] {
            let track_dir = dir.join(track);
            let entries = RecordingStore::new(track_dir.clone()).recover()?;
            if track_dir.is_dir()
                && fs::read_dir(&track_dir)?.any(|e| {
                    e.is_ok_and(|e| e.file_name().to_string_lossy().ends_with(".wav.part"))
                })
            {
                return Err(MeetingError::Invalid); // a recorder still owns the track
            }
            // One recording per track; refuse ambiguity instead of duplicating/misplacing segments.
            if entries.len() > 1 {
                return Err(MeetingError::Invalid);
            }
            if let Some(entry) = entries.first() {
                has_audio = true;
                let info = wav::read_info(&entry.wav)?.ok_or(MeetingError::Invalid)?;
                if info.sample_rate != SAMPLE_RATE || info.channels != 1 || info.bits != 16 {
                    return Err(MeetingError::Invalid);
                }
                let mut file = fs::File::open(&entry.wav)?;
                let samples = file.metadata()?.len().saturating_sub(wav::HEADER_LEN) / 2;
                // Was live schon erkannt wurde, nicht ein zweites Mal erkennen.
                let mut offset = live_through.min(samples);
                file.seek(SeekFrom::Start(wav::HEADER_LEN + offset * 2))?;
                meeting.duration_sec = meeting
                    .duration_sec
                    .max(samples as f64 / SAMPLE_RATE as f64);
                self.save(&meeting)?;
                while offset < samples {
                    let count = (samples - offset).min(CHUNK as u64) as usize;
                    let mut bytes = vec![0; count * 2];
                    file.read_exact(&mut bytes)?;
                    let ts = offset as f64 / SAMPLE_RATE as f64;
                    offset += count as u64;
                    let chunk: Vec<i16> = bytes
                        .chunks_exact(2)
                        .map(|b| i16::from_le_bytes([b[0], b[1]]))
                        .collect();
                    if meeting
                        .segments
                        .iter()
                        .any(|s| s.speaker == speaker && s.ts_sec == ts)
                    {
                        continue;
                    }
                    // Compare mean square before padding. A quiet 10 ms tail must not
                    // turn a decoder's silence hallucination into a transcript.
                    let energy: i64 = chunk.iter().map(|&s| i64::from(s).pow(2)).sum();
                    if energy < 32 * 32 * chunk.len() as i64 {
                        continue;
                    }
                    // Pad only the decoder input. Keep timestamps on the original sample clock.
                    let mut input = wav::to_f32(&chunk);
                    if input.len() < MIN_DECODE_SAMPLES {
                        input.resize(MIN_DECODE_SAMPLES, 0.);
                    }
                    let text = transcribe_long(engine.as_ref(), &input, SAMPLE_RATE)?;
                    if !text.trim().is_empty() {
                        meeting.segments.push(MeetingSegment::new(
                            ts,
                            ts + chunk.len() as f64 / SAMPLE_RATE as f64,
                            speaker,
                            text,
                        ));
                        meeting
                            .segments
                            .sort_by(|a, b| a.ts_sec.total_cmp(&b.ts_sec));
                        self.save(&meeting)?;
                    }
                }
            }
        }
        if !has_audio && !meeting.finished {
            return Err(MeetingError::Invalid);
        }
        self.complete(meeting)
    }

    /// Abschluss nach der Erkennung: Titel aus dem ersten Satz, dann Ready oder ehrlicher Teilstand.
    fn complete(&self, mut meeting: Meeting) -> Result<Meeting> {
        if meeting.title == auto_title(meeting.started, "") {
            meeting.title = auto_title(
                meeting.started,
                meeting
                    .segments
                    .first()
                    .map(|s| s.text.as_str())
                    .unwrap_or(""),
            );
        }
        if meeting.capture_warning.is_some() || meeting.segments.is_empty() {
            self.save(&meeting)?;
            return self.failed(&meeting.id);
        }
        meeting.finished = true;
        meeting.transition(Phase::Ready);
        self.save(&meeting)?;
        meeting_event(&self.home, &meeting.id, MeetingEvent::Completed);
        meeting_event(&self.home, &meeting.id, MeetingEvent::Ready);
        Ok(meeting)
    }
}

pub fn rms(pcm: &[i16]) -> f32 {
    if pcm.is_empty() {
        return 0.;
    }
    (pcm.iter()
        .map(|s| (f64::from(*s) / 32768.).powi(2))
        .sum::<f64>()
        / pcm.len() as f64)
        .sqrt() as f32
}

/// Pegel in dBFS; digitale Stille liegt weit unter `SILENCE_DBFS`.
pub fn dbfs(pcm: &[i16]) -> f32 {
    20. * rms(pcm).max(1e-9).log10()
}

/// Ohne ein einziges Segment vom Call-Ton hörte das Mikrofon alle im Raum.
pub fn is_room(segments: &[MeetingSegment]) -> bool {
    !segments.iter().any(|s| s.speaker == Speaker::Gegenüber)
}

/// Sprechername überall gleich (Live, Detail, Synthese, MCP): „Ich“, „Raum“ oder „Gegenüber“.
pub fn speaker_name(s: Speaker, room: bool) -> &'static str {
    match s {
        Speaker::Du if room => "Raum",
        Speaker::Du => "Ich",
        Speaker::Gegenüber => "Gegenüber",
    }
}

/// Sprecher-Code der Oberfläche (`you`, `room`, `them`); `ui/meetings.js` zeigt daraus `speaker_name`.
pub fn speaker_code(s: Speaker, room: bool) -> &'static str {
    match s {
        Speaker::Du if room => "room",
        Speaker::Du => "you",
        Speaker::Gegenüber => "them",
    }
}

/// Nach so langer Stille oder Datenlücke warnt die Spur.
pub const TRACK_ALERT_MS: u64 = 2_000;
pub const SILENCE_DBFS: f32 = -80.;
/// Ab so viel Rückstand meldet die Oberfläche „Text hängt N s zurück“ (Mac `backlogWarning`).
pub const BACKLOG_WARN_SEC: f64 = 7.;
const RATE: usize = SAMPLE_RATE as usize;
const LIVE_MAX: usize = 10 * RATE;
const LIVE_MIN: usize = 3 * RATE;
const LIVE_TAIL: usize = RATE * 2 / 5;
const LIVE_QUIET_RMS: f32 = 0.01;
const MAX_PENDING: usize = 10 * 60 * RATE;
/// So viele Fenster dürfen bei der Live-Erkennung warten oder laufen; der Rest folgt in späteren Takten.
const LIVE_QUEUE: usize = 8;
const SETTLE_POLL: Duration = Duration::from_millis(50);
const SETTLE_TIMEOUT: Duration = Duration::from_secs(120);
const RETRY_MS: u64 = 5_000;
const LEVEL_HOLD_MS: u64 = 150;
const PARAGRAPH_GAP_SEC: f64 = 1.5;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum TrackHealth {
    #[default]
    Ok,
    NoData,
    Silent,
}

/// Wacht über eine Spur: keine Daten oder Stille unter −80 dBFS länger als 2 s.
#[derive(Debug, Clone)]
pub struct TrackMonitor {
    last_data_ms: u64,
    last_sound_ms: u64,
}

impl TrackMonitor {
    pub fn new(now_ms: u64) -> Self {
        Self { last_data_ms: now_ms, last_sound_ms: now_ms }
    }
    pub fn observe(&mut self, now_ms: u64, pcm: &[i16]) {
        if pcm.is_empty() {
            return;
        }
        self.last_data_ms = now_ms;
        if dbfs(pcm) > SILENCE_DBFS {
            self.last_sound_ms = now_ms;
        }
    }
    pub fn health(&self, now_ms: u64) -> TrackHealth {
        if now_ms.saturating_sub(self.last_data_ms) > TRACK_ALERT_MS {
            TrackHealth::NoData
        } else if now_ms.saturating_sub(self.last_sound_ms) > TRACK_ALERT_MS {
            TrackHealth::Silent
        } else {
            TrackHealth::Ok
        }
    }
    fn quiet_sec(&self, now_ms: u64, health: TrackHealth) -> u64 {
        let since = if health == TrackHealth::NoData { self.last_data_ms } else { self.last_sound_ms };
        now_ms.saturating_sub(since) / 1000
    }
}

fn track_warning(speaker: Speaker, health: TrackHealth, sec: u64) -> Option<String> {
    Some(match (speaker, health) {
        (_, TrackHealth::Ok) => return None,
        (Speaker::Du, TrackHealth::NoData) => format!("Mikrofon liefert seit {sec} s keinen Ton. Ist es noch verbunden?"),
        (Speaker::Du, TrackHealth::Silent) => format!("Mikrofon ist seit {sec} s stumm. Stummschaltung oder Gerät prüfen."),
        (Speaker::Gegenüber, TrackHealth::NoData) => format!("Call-Ton kommt seit {sec} s nicht an. Läuft der Call über dieses Ausgabegerät?"),
        (Speaker::Gegenüber, TrackHealth::Silent) => format!("Call-Ton ist seit {sec} s still. Läuft der Call über dieses Ausgabegerät?"),
    })
}

/// Gerätehinweis der Aufnahme und Spurwarnung der Sitzung zusammen: eine aktive Mikrofon-Warnung (über 2 s Stille oder
/// Ausfall) steht immer vorn, ein fehlendes Ausgabegerät verdeckt sie nie.
pub fn merge_warnings(device: Option<String>, live: Option<&LiveView>) -> Option<String> {
    let session = live.and_then(|v| v.warning.clone());
    let mic_alert = live.is_some_and(|v| v.tracks[0].health != TrackHealth::Ok);
    match (device, session) {
        (Some(d), Some(s)) if d == s => Some(d),
        (Some(d), Some(s)) if mic_alert && !d.starts_with("Mikrofon") => Some(format!("{s} {d}")),
        (Some(d), Some(s)) => Some(format!("{d} {s}")),
        (d, s) => d.or(s),
    }
}

/// Rohe COM/WASAPI-Fehler in ruhige deutsche Hinweise übersetzen. `track` ist „Mikrofon“ oder „Systemton“.
pub fn calm_capture_error(track: &str, raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    let has = |needles: &[&str]| needles.iter().any(|n| lower.contains(n));
    if has(&["0x88890004", "device_invalidated", "invalidated"]) {
        format!("{track} wurde getrennt. Tell verbindet neu, sobald es wieder da ist.")
    } else if has(&["0x8889000a", "device_in_use", "in use"]) {
        format!("{track} wird gerade exklusiv von einer anderen App benutzt.")
    } else if has(&["0x80070005", "access", "zugriff"]) {
        format!("Windows blockiert den Zugriff auf {track}. Bitte unter Einstellungen › Datenschutz › Mikrofon erlauben.")
    } else if has(&["0x80070490", "0x80070002", "not found", "nicht gefunden", "notfound"]) {
        format!("Kein {track} gefunden. Bitte Gerät anschließen oder in den Einstellungen wählen.")
    } else if has(&["0x8889000f", "0x88890010", "service"]) {
        "Der Windows-Audiodienst antwortet nicht. Tell versucht es weiter.".to_string()
    } else if has(&["0x88890008", "format"]) {
        format!("{track}: Das Audioformat wird nicht unterstützt. Bitte ein anderes Gerät wählen.")
    } else if has(&["zeitstempel", "timestamp"]) {
        format!("{track}: Der Zeittakt war gestört. Tell setzt neu auf.")
    } else {
        format!("{track} ist gerade nicht verfügbar. Tell versucht es weiter.")
    }
}

/// Fortlaufende Absätze: aufeinanderfolgende Stücke derselben Person mit höchstens 1,5 s Pause.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Paragraph {
    pub speaker: Speaker,
    pub ts_sec: f64,
    pub end_sec: f64,
    pub text: String,
}

pub fn paragraphs(segments: &[MeetingSegment]) -> Vec<Paragraph> {
    let mut sorted: Vec<&MeetingSegment> = segments.iter().collect();
    sorted.sort_by(|a, b| a.ts_sec.total_cmp(&b.ts_sec));
    let mut out: Vec<Paragraph> = vec![];
    for s in sorted {
        let end = s.end_sec.unwrap_or(s.ts_sec);
        match out.last_mut() {
            Some(p) if p.speaker == s.speaker && s.ts_sec - p.end_sec <= PARAGRAPH_GAP_SEC => {
                p.text = format!("{} {}", p.text, s.text.trim());
                p.end_sec = p.end_sec.max(end);
            }
            _ => out.push(Paragraph { speaker: s.speaker, ts_sec: s.ts_sec, end_sec: end, text: s.text.trim().to_string() }),
        }
    }
    out
}

fn words(text: &str) -> std::collections::HashSet<String> {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_lowercase)
        .collect()
}

/// Hört das Mikrofon nur den Lautsprecher mit? Zeitlich überlappend und mindestens 60 % gemeinsame Wörter (ab 3 Wörtern).
pub fn is_echo(mic: &MeetingSegment, system: &MeetingSegment) -> bool {
    let end = |s: &MeetingSegment| s.end_sec.unwrap_or(s.ts_sec);
    if mic.ts_sec > end(system) + 1. || system.ts_sec > end(mic) + 1. {
        return false;
    }
    let (a, b) = (words(&mic.text), words(&system.text));
    let smaller = a.len().min(b.len());
    smaller >= 3 && a.intersection(&b).count() as f64 / smaller as f64 >= 0.6
}

fn add_live_segment(meeting: &mut Meeting, segment: MeetingSegment) -> bool {
    match segment.speaker {
        Speaker::Du => {
            if meeting.segments.iter().any(|s| s.speaker == Speaker::Gegenüber && is_echo(&segment, s)) {
                return false;
            }
        }
        Speaker::Gegenüber => meeting.segments.retain(|s| s.speaker != Speaker::Du || !is_echo(s, &segment)),
    }
    meeting.segments.push(segment);
    meeting.segments.sort_by(|a, b| a.ts_sec.total_cmp(&b.ts_sec));
    true
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrackView {
    pub level: f32,
    pub health: TrackHealth,
    pub has_data: bool,
    pub live: bool,
}

/// Was die Oberfläche während der Aufnahme sieht. Die Sitzung schreibt, die HTTP-Route liest.
#[derive(Debug, Clone, Default)]
pub struct LiveView {
    pub title: String,
    pub mode: RecordingMode,
    pub segments: Vec<MeetingSegment>,
    pub markers: Vec<MeetingMarker>,
    pub elapsed_sec: f64,
    pub saved_through_sec: Option<f64>,
    pub backlog_sec: f64,
    /// `[Mikrofon, Systemton]`
    pub tracks: [TrackView; 2],
    pub warning: Option<String>,
    pub system_heard: bool,
}

impl LiveView {
    /// Mac-Reihenfolge: Rückstand vor „Gesichert bis“ (Wanduhr HH:MM).
    pub fn status(&self, started: f64) -> Option<String> {
        if self.backlog_sec >= BACKLOG_WARN_SEC {
            return Some(format!("Text hängt {} s zurück", self.backlog_sec.round() as u64));
        }
        let through = self.saved_through_sec?;
        let at = Local
            .timestamp_opt((started + through) as i64, 0)
            .single()
            .map(|t| t.format("%H:%M").to_string())?;
        Some(format!("Gesichert bis {at}"))
    }
}

/// Geteilter Live-Zustand: Ansicht für die Oberfläche und Titelwunsch an die laufende Sitzung.
#[derive(Debug, Default)]
pub struct LiveShared {
    view: Mutex<LiveView>,
    title: Mutex<Option<String>>,
}

impl LiveShared {
    pub fn view(&self) -> LiveView {
        self.view.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }
    /// Titel als Befehl an die laufende Sitzung. Sie übernimmt ihn beim nächsten Takt und spätestens beim Stopp.
    pub fn request_title(&self, title: &str) -> Result<String> {
        let title: String = title.trim().chars().take(200).collect();
        if title.is_empty() {
            return Err(MeetingError::Invalid);
        }
        *self.title.lock().unwrap_or_else(PoisonError::into_inner) = Some(title.clone());
        self.view.lock().unwrap_or_else(PoisonError::into_inner).title = title.clone();
        Ok(title)
    }
}

/// Liefert die geladene Spracherkennung, sobald es eine gibt.
pub type EngineProvider = Arc<dyn Fn() -> Option<SharedEngine> + Send + Sync>;

struct LiveJob {
    track: usize,
    generation: u32,
    start: u64,
    pcm: Vec<i16>,
}

enum LiveOutcome {
    Text(String),
    Silent,
    Failed(String),
    /// Veraltetes Fenster (Spur zurückgespult): nicht dekodiert
    Skipped,
}

struct LiveResult {
    track: usize,
    generation: u32,
    start: u64,
    len: u64,
    outcome: LiveOutcome,
}

/// Ein Fenster erkennen. Das Audio endet mit dieser Funktion.
fn recognize(engine: Option<&SharedEngine>, pcm: Vec<i16>) -> LiveOutcome {
    let energy: i64 = pcm.iter().map(|&s| i64::from(s).pow(2)).sum();
    if pcm.is_empty() || energy < 32 * 32 * pcm.len() as i64 {
        return LiveOutcome::Silent;
    }
    let Some(engine) = engine else {
        return LiveOutcome::Failed("Spracherkennung ist noch nicht bereit.".into());
    };
    let mut input = wav::to_f32(&pcm);
    drop(pcm);
    if input.len() < MIN_DECODE_SAMPLES {
        input.resize(MIN_DECODE_SAMPLES, 0.);
    }
    match transcribe_long(engine.as_ref(), &input, SAMPLE_RATE) {
        Ok(text) if text.trim().is_empty() => LiveOutcome::Silent,
        Ok(text) => LiveOutcome::Text(text.trim().to_string()),
        Err(e) => LiveOutcome::Failed(e.to_string()),
    }
}

/// Aktuelle Generation je Spur, geteilt mit dem Worker: veraltete Fenster überspringt er, statt sie zu dekodieren.
type Generations = Arc<[AtomicU32; 2]>;

struct LiveWorker {
    jobs: mpsc::SyncSender<LiveJob>,
    results: mpsc::Receiver<LiveResult>,
}

impl LiveWorker {
    fn spawn(provider: EngineProvider, generations: Generations, cancelled: Arc<AtomicBool>) -> Option<Self> {
        let (jobs, job_rx) = mpsc::sync_channel::<LiveJob>(LIVE_QUEUE);
        let (result_tx, results) = mpsc::channel();
        thread::Builder::new()
            .name("tell-meeting-live-asr".into())
            .spawn(move || {
                for job in job_rx {
                    if cancelled.load(Ordering::Acquire) {
                        break;
                    }
                    let len = job.pcm.len() as u64;
                    let outcome = if generations[job.track].load(Ordering::Acquire) != job.generation {
                        LiveOutcome::Skipped
                    } else {
                        recognize(provider().as_ref(), job.pcm)
                    };
                    let result = LiveResult { track: job.track, generation: job.generation, start: job.start, len, outcome };
                    if result_tx.send(result).is_err() {
                        break;
                    }
                }
            })
            .ok()?;
        Some(Self { jobs, results })
    }
}

/// Uhr der Sitzung in Millisekunden seit Start; im Test von außen gestellt.
enum Clock {
    Real(Instant),
    Manual(Arc<AtomicU64>),
}

impl Clock {
    fn now_ms(&self) -> u64 {
        match self {
            Self::Real(start) => start.elapsed().as_millis() as u64,
            Self::Manual(now) => now.load(Ordering::Acquire),
        }
    }
}

/// Eine Spur (Mikrofon oder Systemton). `pending` hält das noch nicht erkannte Audio ab `checkpoint` nur im RAM.
struct TrackState {
    index: usize,
    generations: Generations,
    disk: Option<SafeRecorder>,
    samples: u64,
    checkpoint: u64,
    submitted: u64,
    pending: Vec<i16>,
    generation: u32,
    retry_at_ms: u64,
    live: bool,
    level: f32,
    monitor: TrackMonitor,
}

impl TrackState {
    fn new(index: usize, generations: Generations, disk: Option<SafeRecorder>, live: bool) -> Self {
        Self {
            index,
            generations,
            disk,
            samples: 0,
            checkpoint: 0,
            submitted: 0,
            pending: vec![],
            generation: 0,
            retry_at_ms: 0,
            live,
            level: 0.,
            monitor: TrackMonitor::new(0),
        }
    }
    /// Vom Rückstand verworfene Fenster und Fehlversuche starten wieder am Checkpoint.
    fn rewind(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        self.generations[self.index].store(self.generation, Ordering::Release);
        self.submitted = self.checkpoint;
    }
}

const TRACKS: [Speaker; 2] = [Speaker::Du, Speaker::Gegenüber];

fn track_index(speaker: Speaker) -> usize {
    match speaker {
        Speaker::Du => 0,
        Speaker::Gegenüber => 1,
    }
}

pub struct MeetingSession {
    store: MeetingStore,
    meeting: Meeting,
    tracks: [TrackState; 2],
    pub mic_level: f32,
    pub sys_level: f32,
    clock: Clock,
    shared: Arc<LiveShared>,
    provider: Option<EngineProvider>,
    worker: Option<LiveWorker>,
    generations: Generations,
    cancelled: Arc<AtomicBool>,
    inflight: usize,
    live_error: Option<String>,
    lost_sec: f64,
    system_heard: bool,
    segments_changed: bool,
}

impl MeetingSession {
    /// Startet nur mit ausdrücklicher Einwilligung (§ 201 StGB). Im Modus „Nur Text“ entsteht keine Audiodatei.
    pub fn start(
        store: MeetingStore,
        privacy: MeetingPrivacy,
        mode: RecordingMode,
        started: f64,
        consent: RecordingConsent,
    ) -> Result<Self> {
        if !consent.given_at.is_finite() || consent.given_at > started {
            return Err(MeetingError::Invalid);
        }
        let mut meeting = Meeting::new(privacy, started);
        meeting.recording_mode = mode;
        meeting.consent = Some(consent);
        meeting.transition(Phase::Recording);
        store.save(&meeting)?;
        let dir = store.audio_dir(&meeting.id)?;
        let disk = |track: &str| -> Result<Option<SafeRecorder>> {
            Ok(if mode.keeps_audio() { Some(SafeRecorder::start(&dir.join(track), SAMPLE_RATE)?) } else { None })
        };
        let generations: Generations = Arc::new([AtomicU32::new(0), AtomicU32::new(0)]);
        let tracks = [
            TrackState::new(0, generations.clone(), disk("mic")?, false),
            TrackState::new(1, generations.clone(), disk("system")?, false),
        ];
        let shared = Arc::new(LiveShared::default());
        let mut session = Self {
            store,
            meeting,
            tracks,
            mic_level: 0.,
            sys_level: 0.,
            clock: Clock::Real(Instant::now()),
            shared,
            provider: None,
            worker: None,
            generations,
            cancelled: Arc::new(AtomicBool::new(false)),
            inflight: 0,
            live_error: None,
            lost_sec: 0.,
            system_heard: false,
            segments_changed: true,
        };
        session.refresh();
        Ok(session)
    }
    pub fn meeting(&self) -> &Meeting {
        &self.meeting
    }
    pub fn mode(&self) -> RecordingMode {
        self.meeting.recording_mode
    }
    /// Tell-Datenordner (Einstellungen wie das gewählte Mikrofon)
    pub fn home(&self) -> &Path {
        &self.store.home
    }
    /// Live-Zustand für die Oberfläche und Titelbefehle
    pub fn live(&self) -> Arc<LiveShared> {
        self.shared.clone()
    }
    /// Live-Transkript einschalten. Vor der ersten Audioprobe aufrufen.
    pub fn set_engine_provider(&mut self, provider: EngineProvider) {
        for t in &mut self.tracks {
            if t.samples == 0 {
                t.live = true;
            }
        }
        self.provider = Some(provider);
    }
    /// Abbruch-Schalter: gesetzt, enden Live-Worker, `settle()` und die Resterkennung beim Abschluss sofort.
    pub fn cancel_handle(&self) -> Arc<AtomicBool> {
        self.cancelled.clone()
    }
    /// Schneller Abschluss bei Fehler oder Panik: kein Warten auf laufende Erkennungen, keine Resterkennung.
    /// Mit Audio bleibt die Aufnahme erhalten und wird später erkannt; „Nur Text“ verwirft den Rest wie gewählt.
    pub fn abort(self, warning: Option<String>) -> Result<Meeting> {
        self.cancelled.store(true, Ordering::Release);
        self.finish_with_warning(None, warning)
    }
    /// Deterministische Uhr (Millisekunden) für Tests
    pub fn use_manual_clock(&mut self, now_ms: Arc<AtomicU64>) {
        let now = now_ms.load(Ordering::Acquire);
        self.clock = Clock::Manual(now_ms);
        for t in &mut self.tracks {
            t.monitor = TrackMonitor::new(now);
        }
        self.refresh();
    }
    pub fn set_title(&mut self, title: String) -> Result<()> {
        let trimmed = title.trim();
        if !trimmed.is_empty() {
            let before = std::mem::replace(&mut self.meeting.title, trimmed.to_string());
            if let Err(error) = self.store.save(&self.meeting) {
                self.meeting.title = before;
                return Err(error);
            }
        }
        self.refresh();
        Ok(())
    }
    /// Notizzeile im laufenden Meeting; `ts_sec` = Meeting-Sekunde des Tastendrucks (Anker nur beim ersten Zeichen)
    pub fn write_note(&mut self, note_id: Option<&str>, text: &str, ts_sec: f64) -> Result<Option<NoteLine>> {
        if !ts_sec.is_finite() || ts_sec < 0. {
            return Err(MeetingError::Invalid);
        }
        let before = self.meeting.notes.clone();
        let line = self.meeting.upsert_note(note_id, text, ts_sec);
        if let Err(error) = self.store.save(&self.meeting) {
            self.meeting.notes = before;
            return Err(error);
        }
        Ok(line)
    }
    pub fn samples(&self, speaker: Speaker) -> u64 {
        self.tracks[track_index(speaker)].samples
    }
    pub fn push(&mut self, speaker: Speaker, pcm: &[i16]) -> Result<()> {
        self.append(speaker, pcm, true)?;
        self.tick();
        Ok(())
    }
    /// Insert silence for packets received after an idle loopback gap; alignment is on a common sample timeline.
    pub fn push_at(&mut self, speaker: Speaker, start_sample: u64, pcm: &[i16]) -> Result<()> {
        let current = self.samples(speaker);
        let mut gap = start_sample.saturating_sub(current);
        let zeros = [0; RATE];
        while gap > 0 {
            let n = gap.min(zeros.len() as u64) as usize;
            self.append(speaker, &zeros[..n], false)?;
            gap -= n as u64;
        }
        let overlap = current.saturating_sub(start_sample).min(pcm.len() as u64) as usize;
        self.push(speaker, &pcm[overlap..])
    }

    /// Gap-Füllung (`real = false`) zählt nicht als Lebenszeichen der Spur.
    fn append(&mut self, speaker: Speaker, pcm: &[i16], real: bool) -> Result<()> {
        let now = self.clock.now_ms();
        let keeps_audio = self.mode().keeps_audio();
        let i = track_index(speaker);
        let t = &mut self.tracks[i];
        if let Some(disk) = &mut t.disk {
            disk.write_block(pcm)?;
        }
        t.samples += pcm.len() as u64;
        // Ohne Live-Erkennung liegt das Audio nur auf der Platte; der Checkpoint bleibt, wo live aufgehört hat.
        let buffered = t.live || !keeps_audio;
        if buffered {
            t.pending.extend_from_slice(pcm);
        }
        if real && !pcm.is_empty() {
            t.monitor.observe(now, pcm);
            t.level = rms(pcm);
            match speaker {
                Speaker::Du => self.mic_level = t.level,
                Speaker::Gegenüber => {
                    self.sys_level = t.level;
                    self.system_heard |= dbfs(pcm) > SILENCE_DBFS;
                }
            }
        }
        let t = &mut self.tracks[i];
        let backlog = (t.samples - t.checkpoint) as usize;
        if buffered && backlog > MAX_PENDING {
            if keeps_audio {
                // Das Audio liegt auf der Platte; der Rest wird nach dem Stopp erkannt.
                t.live = false;
                t.pending = vec![];
                t.rewind();
            } else {
                // Ältesten Ton verwerfen. Schon eingereihte Fenster tragen eine eigene Kopie und liefern ihren Text
                // noch; erneut eingereiht wird nichts, verloren ist nur Ton, der nie eingereiht war.
                let drop = backlog - MAX_PENDING;
                let old = t.checkpoint;
                t.pending.drain(..drop);
                t.checkpoint += drop as u64;
                self.lost_sec += t.checkpoint.saturating_sub(t.submitted.max(old)) as f64 / SAMPLE_RATE as f64;
                t.submitted = t.submitted.max(t.checkpoint);
            }
        }
        Ok(())
    }

    /// Ein Takt der Aufnahmeschleife: Titelbefehl übernehmen, Ergebnisse einsammeln, Fenster schneiden, Ansicht auffrischen.
    pub fn tick(&mut self) {
        while let Some(result) = self.worker.as_ref().and_then(|w| w.results.try_recv().ok()) {
            self.accept(result);
        }
        for i in 0..TRACKS.len() {
            self.submit(i, false);
        }
        self.refresh();
    }

    /// Wartet, bis alle laufenden Erkennungen zurück sind (Tests und Stopp).
    /// Ein gesetzter Abbruch-Schalter beendet das Warten sofort.
    pub fn settle(&mut self) {
        let mut waited = Duration::ZERO;
        while self.inflight > 0 && !self.cancelled.load(Ordering::Acquire) {
            match self.worker.as_ref().map(|w| w.results.recv_timeout(SETTLE_POLL)) {
                Some(Ok(result)) => {
                    waited = Duration::ZERO;
                    self.accept(result);
                }
                Some(Err(mpsc::RecvTimeoutError::Timeout)) if waited < SETTLE_TIMEOUT => waited += SETTLE_POLL,
                _ => break,
            }
        }
        if self.inflight > 0 {
            self.inflight = 0;
            for t in &mut self.tracks {
                t.rewind();
            }
        }
        self.refresh();
    }

    fn submit(&mut self, i: usize, flush: bool) {
        let Some(provider) = &self.provider else { return };
        let now = self.clock.now_ms();
        let t = &mut self.tracks[i];
        if !t.live || now < t.retry_at_ms {
            return;
        }
        // Höchstens `LIVE_QUEUE` Fenster unterwegs; was nicht passt, folgt im nächsten Takt.
        while self.inflight < LIVE_QUEUE {
            let available = (t.samples - t.submitted) as usize;
            let offset = (t.submitted - t.checkpoint) as usize;
            let end = offset + available;
            let take = if available >= LIVE_MAX {
                LIVE_MAX
            } else if available > 0 && (flush || (available >= LIVE_MIN && rms(&t.pending[end - LIVE_TAIL..end]) < LIVE_QUIET_RMS)) {
                available
            } else {
                return;
            };
            if self.worker.is_none() {
                self.worker = LiveWorker::spawn(provider.clone(), self.generations.clone(), self.cancelled.clone());
            }
            let Some(worker) = &self.worker else { return };
            let job = LiveJob { track: i, generation: t.generation, start: t.submitted, pcm: t.pending[offset..offset + take].to_vec() };
            if worker.jobs.try_send(job).is_err() {
                return;
            }
            t.submitted += take as u64;
            self.inflight += 1;
        }
    }

    fn accept(&mut self, result: LiveResult) {
        self.inflight = self.inflight.saturating_sub(1);
        let now = self.clock.now_ms();
        let t = &mut self.tracks[result.track];
        // Nach einem Verwurf (`MAX_PENDING`) kann ein Fenster vor dem Checkpoint beginnen; es liefert trotzdem Text.
        if result.generation != t.generation || result.start > t.checkpoint {
            return;
        }
        let text = match result.outcome {
            LiveOutcome::Skipped => return,
            LiveOutcome::Failed(reason) => {
                let gone = t.checkpoint.saturating_sub(result.start).min(result.len);
                self.lost_sec += gone as f64 / SAMPLE_RATE as f64;
                t.rewind();
                t.retry_at_ms = now + RETRY_MS;
                self.live_error = Some(format!("Live-Text pausiert: {reason} Der Ton bleibt erhalten und wird nachgeholt."));
                return;
            }
            LiveOutcome::Text(text) => Some(text),
            LiveOutcome::Silent => None,
        };
        let end = result.start + result.len;
        let advance = end.saturating_sub(t.checkpoint);
        t.pending.drain(..(advance as usize).min(t.pending.len()));
        t.checkpoint += advance;
        let (start, end) = (result.start as f64 / SAMPLE_RATE as f64, end as f64 / SAMPLE_RATE as f64);
        self.live_error = None;
        if let Some(text) = text {
            let segment = MeetingSegment::new(start, end, TRACKS[result.track], text);
            self.segments_changed |= add_live_segment(&mut self.meeting, segment);
        }
        self.meeting.live_through = LiveCheckpoint { mic: self.tracks[0].checkpoint, system: self.tracks[1].checkpoint };
        if let Err(error) = self.store.save(&self.meeting) {
            self.live_error = Some(format!("Text konnte nicht gesichert werden: {error}"));
        }
    }

    fn apply_title_request(&mut self) {
        let requested = self.shared.title.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(title) = requested {
            let before = std::mem::replace(&mut self.meeting.title, title.clone());
            if self.store.save(&self.meeting).is_err() {
                // Beim nächsten Takt erneut versuchen; der Wunsch geht nicht verloren.
                self.meeting.title = before;
                let mut slot = self.shared.title.lock().unwrap_or_else(PoisonError::into_inner);
                slot.get_or_insert(title);
            }
        }
    }

    fn refresh(&mut self) {
        self.apply_title_request();
        let now = self.clock.now_ms();
        let live_tracks: Vec<&TrackState> = self.tracks.iter().filter(|t| t.samples > 0 && (t.live || !self.mode().keeps_audio())).collect();
        let saved_through_sec = live_tracks
            .iter()
            .map(|t| t.checkpoint)
            .min()
            .filter(|&c| c > 0)
            .map(|c| c as f64 / SAMPLE_RATE as f64);
        let backlog_sec = live_tracks
            .iter()
            .map(|t| (t.samples - t.checkpoint) as f64 / SAMPLE_RATE as f64)
            .fold(0., f64::max);
        let tracks = [0, 1].map(|i| {
            let t = &self.tracks[i];
            TrackView {
                level: if now.saturating_sub(t.monitor.last_data_ms) <= LEVEL_HOLD_MS { t.level } else { 0. },
                health: t.monitor.health(now),
                has_data: t.samples > 0,
                live: t.live,
            }
        });
        let warning = TRACKS
            .iter()
            .zip(&tracks)
            .find_map(|(&speaker, view)| {
                // Loopback liefert bei Stille keine Pakete: Call-Ton warnt nur, wenn er schon zu hören war und dann ausbleibt.
                if speaker == Speaker::Gegenüber && (view.health != TrackHealth::NoData || !self.system_heard) {
                    return None;
                }
                track_warning(speaker, view.health, self.tracks[track_index(speaker)].monitor.quiet_sec(now, view.health))
            })
            .or_else(|| self.live_error.clone())
            .or_else(|| (self.lost_sec > 0.).then(|| format!(
                "Spracherkennung kam nicht hinterher: {} s Ton ohne Text verworfen.",
                self.lost_sec.round() as u64
            )));
        let elapsed_sec = self.tracks.iter().map(|t| t.samples).max().unwrap_or(0) as f64 / SAMPLE_RATE as f64;
        let mut view = self.shared.view.lock().unwrap_or_else(PoisonError::into_inner);
        if self.shared.title.lock().unwrap_or_else(PoisonError::into_inner).is_none() {
            view.title = self.meeting.title.clone();
        }
        view.mode = self.meeting.recording_mode;
        if std::mem::take(&mut self.segments_changed) {
            view.segments = self.meeting.segments.clone();
        }
        view.markers = self.meeting.markers.clone();
        view.elapsed_sec = elapsed_sec;
        view.saved_through_sec = saved_through_sec;
        view.backlog_sec = backlog_sec;
        view.tracks = tracks;
        view.warning = warning;
        view.system_heard = self.system_heard;
    }

    pub fn mark(&mut self, ts_sec: f64, text: String) -> Result<()> {
        if !ts_sec.is_finite() || ts_sec < 0. {
            return Err(MeetingError::Invalid);
        }
        self.meeting.markers.push(MeetingMarker { ts_sec, text });
        if let Err(error) = self.store.save(&self.meeting) {
            self.meeting.markers.pop();
            return Err(error);
        }
        self.refresh();
        Ok(())
    }
    /// Both WAVs are finalized before calling ASR. Drop on error still leaves the .wav.part recoverable.
    pub fn finish(self, engine: Option<&SharedEngine>) -> Result<Meeting> {
        self.finish_with_warning(engine, None)
    }

    pub fn finish_with_warning(mut self, engine: Option<&SharedEngine>, warning: Option<String>) -> Result<Meeting> {
        self.settle();
        self.apply_title_request();
        let cancelled = self.cancelled.load(Ordering::Acquire);
        let Self { store, mut meeting, tracks, provider, .. } = self;
        meeting.duration_sec = tracks.iter().map(|t| t.samples).max().unwrap_or(0) as f64 / SAMPLE_RATE as f64;
        meeting.capture_warning = warning;
        meeting.live_through = LiveCheckpoint { mic: tracks[0].checkpoint, system: tracks[1].checkpoint };
        if meeting.recording_mode.keeps_audio() {
            meeting.transition(Phase::FinalizingAudio);
            store.save(&meeting)?;
            let [mic, system] = tracks.map(|t| t.disk.map(SafeRecorder::finish).transpose());
            if let Err(error) = mic.and(system) {
                store.failed(&meeting.id)?;
                return Err(error.into());
            }
            return match engine {
                Some(engine) => store.transcribe_saved(&meeting.id, engine),
                None => store.failed(&meeting.id),
            };
        }
        // Nur Text: Rest aus dem RAM erkennen, danach ist das Audio weg.
        meeting.transition(Phase::Transcribing);
        store.save(&meeting)?;
        // Abbruch: keine Resterkennung, die Minuten dauern könnte.
        let engine = if cancelled { None } else { engine.cloned().or_else(|| provider.and_then(|p| p())) };
        let mut lost = false;
        for (i, mut t) in tracks.into_iter().enumerate() {
            let mut start = t.checkpoint;
            let mut pending = std::mem::take(&mut t.pending);
            while !pending.is_empty() && !lost {
                let rest = pending.split_off(pending.len().min(LIVE_MAX));
                let len = pending.len() as u64;
                match recognize(engine.as_ref(), std::mem::replace(&mut pending, rest)) {
                    LiveOutcome::Text(text) => {
                        let ts = start as f64 / SAMPLE_RATE as f64;
                        let end = (start + len) as f64 / SAMPLE_RATE as f64;
                        add_live_segment(&mut meeting, MeetingSegment::new(ts, end, TRACKS[i], text));
                    }
                    LiveOutcome::Silent | LiveOutcome::Skipped => {}
                    LiveOutcome::Failed(_) => lost = true,
                }
                start += len;
                meeting.live_through = LiveCheckpoint {
                    mic: if i == 0 { start } else { meeting.live_through.mic },
                    system: if i == 1 { start } else { meeting.live_through.system },
                };
                store.save(&meeting)?;
            }
        }
        if lost && cancelled {
            meeting.capture_warning.get_or_insert_with(|| {
                "Aufnahme wurde abgebrochen. Der restliche Ton wurde wie gewählt nicht gespeichert.".into()
            });
        } else if lost {
            meeting.capture_warning.get_or_insert_with(|| {
                "Spracherkennung war nicht verfügbar. Der restliche Ton wurde wie gewählt nicht gespeichert.".into()
            });
        }
        store.complete(meeting)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Engine;
    impl tell_core::asr::AsrEngine for Engine {
        fn name(&self) -> String {
            "test".into()
        }
        fn transcribe(
            &self,
            samples: &[f32],
            _: u32,
        ) -> std::result::Result<String, tell_core::asr::AsrError> {
            assert!(samples.len() >= MIN_DECODE_SAMPLES);
            Ok("Projekt Besprechung".into())
        }
    }
    #[test]
    fn missing_output_device_never_hides_a_silent_microphone() {
        let sys = Some("Systemton wurde getrennt. Tell verbindet neu, sobald es wieder da ist.".to_string());
        let mut view = LiveView { warning: track_warning(Speaker::Du, TrackHealth::Silent, 3), ..Default::default() };
        view.tracks[0].health = TrackHealth::Silent;
        let merged = merge_warnings(sys.clone(), Some(&view)).unwrap();
        assert!(merged.starts_with("Mikrofon ist seit 3 s stumm"), "{merged}");
        assert!(merged.contains("Systemton wurde getrennt"), "{merged}");
        view.tracks[0].health = TrackHealth::Ok;
        view.warning = None;
        assert_eq!(merge_warnings(sys.clone(), Some(&view)), sys);
        assert_eq!(merge_warnings(None, None), None);
    }

    #[test]
    fn speaker_names_match_across_live_detail_and_synthesis() {
        let du = MeetingSegment::new(0., 1., Speaker::Du, "Hallo".into());
        let them = MeetingSegment::new(1., 2., Speaker::Gegenüber, "Hi".into());
        assert!(is_room(std::slice::from_ref(&du)));
        assert!(!is_room(&[du.clone(), them]));
        assert_eq!((speaker_name(Speaker::Du, true), speaker_code(Speaker::Du, true)), ("Raum", "room"));
        assert_eq!((speaker_name(Speaker::Du, false), speaker_code(Speaker::Du, false)), ("Ich", "you"));
        assert_eq!((speaker_name(Speaker::Gegenüber, true), speaker_code(Speaker::Gegenüber, false)), ("Gegenüber", "them"));
    }

    #[test]
    fn colliding_save_cannot_make_point_meeting_exportable() {
        let dir = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(dir.path());
        let mut local = Meeting::new(MeetingPrivacy::Standard, 1.);
        local.sync_profile = Some("point".into());
        local.finished = true;
        store.save(&local).unwrap();
        let mut changed = local.clone();
        changed.sync_profile = Some("privat".into());
        assert!(matches!(store.save(&changed), Err(MeetingError::Invalid)));
        assert_eq!(store.get_optional(&local.id).unwrap().unwrap(), local);
    }

    #[test]
    fn short_voiced_tail_survives_chunk_boundary_and_restart() {
        let dir = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(dir.path());
        let mut session = MeetingSession::start(
            store.clone(),
            MeetingPrivacy::Local, RecordingMode::LocalAudio,
            1.,
            RecordingConsent { given_at: 1., by: ConsentChannel::Verbal },
        ).unwrap();
        session.push(Speaker::Du, &vec![0; CHUNK]).unwrap();
        session.push(Speaker::Du, &[12000; 320]).unwrap();
        session.mark(30., "tail".into()).unwrap();
        let id = session.meeting().id.clone();
        drop(session);
        let engine: SharedEngine = std::sync::Arc::new(Engine);
        for _ in 0..2 {
            let reopened = MeetingStore::new(dir.path());
            let meeting = reopened.transcribe_saved(&id, &engine).unwrap();
            assert!(meeting.finished);
            assert_eq!(meeting.duration_sec, 30.02);
            assert_eq!(meeting.markers.len(), 1);
            assert_eq!(meeting.segments.len(), 1);
            assert_eq!(meeting.segments[0].ts_sec, 30.);
            assert_eq!(meeting.segments[0].end_sec, Some(30.02));
            assert!(reopened.exportable().unwrap().is_empty());
        }
    }

    #[test]
    fn missing_track_and_silence_never_report_ready() {
        for warning in [None, Some("Systemton fehlt".to_string())] {
            let tmp = tempfile::tempdir().unwrap();
            let store = MeetingStore::new(tmp.path());
            let mut session = MeetingSession::start(store.clone(), MeetingPrivacy::Standard, RecordingMode::LocalAudio, 1.,
                RecordingConsent { given_at: 1., by: ConsentChannel::Verbal }).unwrap();
            let level = if warning.is_none() { 2 } else { 1234 };
            session.push(Speaker::Du, &[level; 16000]).unwrap();
            let engine: SharedEngine = std::sync::Arc::new(Engine);
            let m = session.finish_with_warning(Some(&engine), warning.clone()).unwrap();
            let expected = if warning.is_none() { Phase::FailedRetryable } else { Phase::PartialRecovery };
            assert_eq!(m.finished, warning.is_some());
            assert_eq!(store.exportable().unwrap().len(), usize::from(warning.is_some()));
            assert_eq!(m.duration_sec, 1.);
            if warning.is_some() { assert_ne!(m.title, auto_title(m.started, "")); }
            assert_eq!(m.pending_notices.len(), 1);
            assert_eq!(m.pending_notices[0].phase, expected);
            assert_eq!(m.capture_warning, warning);
            if warning.is_some() {
                assert_eq!(store.transcribe_saved(&m.id, &engine).unwrap(), m);
            }
            assert_eq!(store.get_optional(&m.id).unwrap().unwrap(), m);
        }
    }

    #[test]
    fn dual_track_and_privacy() {
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let mut s = MeetingSession::start(
            store.clone(),
            MeetingPrivacy::Local, RecordingMode::LocalAudio,
            1.,
            RecordingConsent {
                given_at: 1.,
                by: ConsentChannel::Verbal,
            },
        )
        .unwrap();
        s.push(Speaker::Du, &[16384; 16000]).unwrap();
        s.push_at(Speaker::Gegenüber, 8000, &[8192; 16000]).unwrap();
        assert_eq!(s.mic_level, 0.5);
        s.mark(0.5, "Entscheidung".into()).unwrap();
        let engine: SharedEngine = std::sync::Arc::new(Engine);
        let m = s.finish(Some(&engine)).unwrap();
        assert_eq!(m.duration_sec, 1.5);
        assert_eq!(m.segments.len(), 2);
        assert_eq!(m.segments[1].speaker, Speaker::Gegenüber);
        assert!(m.to_markdown().is_empty());
        assert_eq!(store.list().unwrap()[0], m);
        assert!(store.exportable().unwrap().is_empty());
        let mut downgraded = m;
        downgraded.privacy = MeetingPrivacy::Standard;
        assert!(store.save(&downgraded).is_err());
        assert!(store.get_optional("../outside").is_err());
    }
    #[test]
    fn failure_persists_first_chunk_and_retry_recovers_the_rest() {
        struct FailSecond(std::sync::atomic::AtomicUsize);
        impl tell_core::asr::AsrEngine for FailSecond {
            fn name(&self) -> String {
                "failure-injection".into()
            }
            fn transcribe(
                &self,
                _: &[f32],
                _: u32,
            ) -> std::result::Result<String, tell_core::asr::AsrError> {
                if self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed) == 0 {
                    Ok("Erster Teil".into())
                } else {
                    Err(tell_core::asr::AsrError::Decode("injected".into()))
                }
            }
        }
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let mut session = MeetingSession::start(
            store.clone(),
            MeetingPrivacy::Standard, RecordingMode::LocalAudio,
            1.,
            RecordingConsent {
                given_at: 1.,
                by: ConsentChannel::Chat,
            },
        )
        .unwrap();
        let id = session.meeting().id.clone();
        session
            .push(Speaker::Du, &vec![2000; CHUNK + SAMPLE_RATE as usize])
            .unwrap();
        let failing: SharedEngine = std::sync::Arc::new(FailSecond(0.into()));
        assert!(session.finish(Some(&failing)).is_err());
        let partial = store.get_optional(&id).unwrap().unwrap();
        assert!(partial.finished);
        assert_eq!(partial.lifecycle.as_ref().unwrap().phase, Phase::PartialRecovery);
        assert_eq!(partial.pending_notices.len(), 1);
        assert_eq!(partial.segments.len(), 1);
        assert_eq!(partial.segments[0].text, "Erster Teil");
        let engine: SharedEngine = std::sync::Arc::new(Engine);
        let completed = store.transcribe_saved(&id, &engine).unwrap();
        assert_eq!(completed.segments.len(), 2);
        assert_eq!(completed.segments[0].text, "Erster Teil");
        assert_eq!(completed.segments[1].ts_sec, 30.);
        assert!(completed.finished);
        let ready = completed.lifecycle.unwrap();
        assert_eq!(ready.phase, Phase::Ready);
        assert!(ready.changed_at_ms >= partial.lifecycle.unwrap().changed_at_ms);
        let restarted = MeetingStore::new(tmp.path());
        let notices = restarted.get_optional(&id).unwrap().unwrap().pending_notices;
        assert_eq!(notices.len(), 2);
        for _ in 0..2 {
            restarted.acknowledge(&id, notices[0].notice_id.as_ref().unwrap()).unwrap();
            assert_eq!(restarted.get_optional(&id).unwrap().unwrap().pending_notices, vec![ready.clone()]);
        }
        restarted.acknowledge(&id, ready.notice_id.as_ref().unwrap()).unwrap();
        assert!(restarted.get_optional(&id).unwrap().unwrap().pending_notices.is_empty());
    }

    #[test]
    fn interrupted_transitions_produce_one_durable_notice_across_restarts() {
        for phase in [Phase::Recording, Phase::FinalizingAudio, Phase::Transcribing] {
            let tmp = tempfile::tempdir().unwrap();
            let mut meeting = Meeting::new(MeetingPrivacy::Local, 1.);
            meeting.transition(phase);
            MeetingStore::new(tmp.path()).save(&meeting).unwrap();
            let mut first = None;
            for _ in 0..3 {
                let store = MeetingStore::new(tmp.path());
                store.recover_interrupted().unwrap();
                let m = store.get_optional(&meeting.id).unwrap().unwrap();
                assert_eq!(m.pending_notices.len(), 1);
                assert_eq!(m.pending_notices[0].phase, Phase::FailedRetryable);
                assert_eq!(first.get_or_insert(m.pending_notices[0].clone()), &m.pending_notices[0]);
            }
        }
    }

    #[test]
    fn old_meeting_json_loads_and_notes_survive_finish() {
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let dir = tmp.path().join("data/meetings");
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("alt-1.json"),
            r#"{"id":"alt-1","title":"Alt","started":1.0,"privacy":"standard","segments":[{"ts_sec":0.0,"speaker":"Du","text":"Wir haben beschlossen, das Budget zu erhöhen."}]}"#,
        )
        .unwrap();
        let old = store.get_optional("alt-1").unwrap().unwrap();
        assert!(old.notes.is_empty() && old.synthesis.is_none());
        let with_note = store.write_note("alt-1", None, "Budget", 3.).unwrap();
        let note_id = with_note.notes[0].id.clone();
        let edited = store.write_note("alt-1", Some(&note_id), "Budget erhöhen", 50.).unwrap();
        assert_eq!(edited.notes[0].anchor_sec, 3.);
        let done = store.synthesize("alt-1").unwrap();
        let s = done.synthesis.as_ref().unwrap();
        assert_eq!(s.enriched_notes[0].additions[0].kind, EvidenceKind::Decision);
        assert!(done.to_markdown().contains("Beschluss:"));
        assert!(store.set_todo_done("alt-1", 7, true).is_err());

        let mut s = MeetingSession::start(
            store.clone(),
            MeetingPrivacy::Local, RecordingMode::LocalAudio,
            1.,
            RecordingConsent { given_at: 1., by: ConsentChannel::Verbal },
        )
        .unwrap();
        let n = s.write_note(None, "E", 2.5).unwrap().unwrap();
        s.write_note(Some(&n.id), "Entscheidung Budget", 9.).unwrap();
        assert!(s.write_note(None, "x", f64::NAN).is_err());
        s.push(Speaker::Du, &[1000; 1600]).unwrap();
        let m = s.finish(None).unwrap();
        let reloaded = store.get_optional(&m.id).unwrap().unwrap();
        assert_eq!(reloaded.notes, vec![NoteLine { id: n.id, text: "Entscheidung Budget".into(), anchor_sec: 2.5 }]);
    }

    #[test]
    fn abandoned_recording_can_be_transcribed() {
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let mut s = MeetingSession::start(
            store.clone(),
            MeetingPrivacy::Standard, RecordingMode::LocalAudio,
            1.,
            RecordingConsent {
                given_at: 1.,
                by: ConsentChannel::Verbal,
            },
        )
        .unwrap();
        let id = s.meeting().id.clone();
        s.push(Speaker::Du, &[2000; 16000]).unwrap();
        drop(s);
        let engine: SharedEngine = std::sync::Arc::new(Engine);
        assert!(store.transcribe_saved(&id, &engine).unwrap().finished);
        assert_eq!(store.exportable().unwrap().len(), 1);
        assert_eq!(
            store.transcribe_saved(&id, &engine).unwrap().segments.len(),
            1
        );
    }
}
