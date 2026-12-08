//! Local meeting metadata and durable dual-track recording. No network access.
use chrono::{Local, TimeZone};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
};
use tell_core::{
    asr::{transcribe_long, SharedEngine},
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
    pub consent: Option<RecordingConsent>,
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
            consent: None,
            sync_profile: None,
            sync_meta: None,
            notes: vec![],
            synthesis: None,
        }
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

// IDs are used as path components on Windows too (no alternate data streams or reserved device names).
pub(crate) fn valid_id(id: &str) -> bool {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return false;
    }
    let up = id.to_ascii_uppercase();
    !matches!(
        up.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN" | "CONOUT"
    ) && !(up.len() == 4
        && (up.starts_with("COM") || up.starts_with("LPT"))
        && up.as_bytes()[3].is_ascii_digit())
}

#[derive(Debug, Clone)]
pub struct MeetingStore {
    root: PathBuf,
}
impl MeetingStore {
    pub fn new(home: &Path) -> Self {
        Self {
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
    pub fn save(&self, m: &Meeting) -> Result<()> {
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
            if m.privacy != old.privacy {
                return Err(MeetingError::Invalid);
            }
        }
        ensure_private_dir(&self.root)?;
        write_atomic(&path, &serde_json::to_vec_pretty(m)?)?;
        Ok(())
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
            .filter(|m| m.privacy == MeetingPrivacy::Standard && m.finished)
            .collect())
    }
    // Only sync may delete standard metadata; audio is deliberately retained.
    pub(crate) fn delete_standard(&self, id: &str) -> Result<()> {
        if self
            .get_optional(id)?
            .is_some_and(|m| m.privacy == MeetingPrivacy::Standard && m.finished)
        {
            fs::remove_file(self.path(id)?)?;
        }
        Ok(())
    }

    /// Explicit, user-confirmed one-way promotion from Local to Standard for sync.
    pub fn promote_to_standard(&self, id: &str) -> Result<Meeting> {
        let mut meeting = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        if meeting.privacy == MeetingPrivacy::Standard {
            return Ok(meeting);
        }
        meeting.privacy = MeetingPrivacy::Standard;
        ensure_private_dir(&self.root)?;
        write_atomic(&self.path(&meeting.id)?, &serde_json::to_vec_pretty(&meeting)?)?;
        Ok(meeting)
    }

    /// Notizzeile eines gespeicherten (beendeten) Meetings schreiben. Während einer laufenden Aufnahme
    /// `MeetingSession::write_note` nutzen, sonst überschreibt die Sitzung die Änderung.
    pub fn write_note(&self, id: &str, note_id: Option<&str>, text: &str, now_sec: f64) -> Result<Meeting> {
        let mut meeting = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        meeting.upsert_note(note_id, text, now_sec);
        self.save(&meeting)?;
        Ok(meeting)
    }

    /// Belegte Notizen lokal erzeugen und speichern. Erledigt-Häkchen bestehender To-dos bleiben erhalten.
    pub fn synthesize(&self, id: &str) -> Result<Meeting> {
        let mut meeting = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        let mut fresh = meeting.synthesize();
        if let Some(old) = &meeting.synthesis {
            for t in &mut fresh.todos {
                t.done = old.todos.iter().any(|o| o.done && o.text == t.text);
            }
        }
        meeting.synthesis = Some(fresh);
        self.save(&meeting)?;
        Ok(meeting)
    }

    /// Vorschlag eines lokalen Modells übernehmen; unbelegte Aussagen fallen heraus (`enforce_evidence`).
    pub fn store_synthesis(&self, id: &str, candidate: MeetingSynthesis) -> Result<Meeting> {
        let mut meeting = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        meeting.synthesis = Some(crate::meeting_synthesis::enforce_evidence(candidate, &meeting));
        self.save(&meeting)?;
        Ok(meeting)
    }

    /// To-do abhaken oder wieder öffnen
    pub fn set_todo_done(&self, id: &str, index: usize, done: bool) -> Result<Meeting> {
        let mut meeting = self.get_optional(id)?.ok_or(MeetingError::Invalid)?;
        let todo = meeting
            .synthesis
            .as_mut()
            .and_then(|s| s.todos.get_mut(index))
            .ok_or(MeetingError::Invalid)?;
        todo.done = done;
        self.save(&meeting)?;
        Ok(meeting)
    }

    /// Explicitly delete a meeting and its local audio files.
    pub fn delete(&self, id: &str) -> Result<bool> {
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
        let dir = self.audio_dir(id)?;
        let mut has_audio = false;
        for (track, speaker) in [("mic", Speaker::Du), ("system", Speaker::Gegenüber)] {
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
                file.seek(SeekFrom::Start(wav::HEADER_LEN))?;
                meeting.duration_sec = meeting
                    .duration_sec
                    .max(samples as f64 / SAMPLE_RATE as f64);
                let mut offset = 0;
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
                    if chunk.len() < SAMPLE_RATE as usize / 10 || chunk.iter().all(|&s| s == 0) {
                        continue;
                    }
                    let text = transcribe_long(engine.as_ref(), &wav::to_f32(&chunk), SAMPLE_RATE)?;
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
        meeting.finished = true;
        self.save(&meeting)?;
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

pub struct MeetingSession {
    store: MeetingStore,
    meeting: Meeting,
    mic: SafeRecorder,
    system: SafeRecorder,
    pub mic_level: f32,
    pub sys_level: f32,
}

impl MeetingSession {
    pub fn start(
        store: MeetingStore,
        privacy: MeetingPrivacy,
        started: f64,
        consent: RecordingConsent,
    ) -> Result<Self> {
        if !consent.given_at.is_finite() || consent.given_at > started {
            return Err(MeetingError::Invalid);
        }
        let mut meeting = Meeting::new(privacy, started);
        meeting.consent = Some(consent);
        store.save(&meeting)?;
        let dir = store.audio_dir(&meeting.id)?;
        Ok(Self {
            store,
            meeting,
            mic: SafeRecorder::start(&dir.join("mic"), SAMPLE_RATE)?,
            system: SafeRecorder::start(&dir.join("system"), SAMPLE_RATE)?,
            mic_level: 0.,
            sys_level: 0.,
        })
    }
    pub fn meeting(&self) -> &Meeting {
        &self.meeting
    }
    pub fn set_title(&mut self, title: String) -> Result<()> {
        let trimmed = title.trim();
        if !trimmed.is_empty() {
            self.meeting.title = trimmed.to_string();
            self.store.save(&self.meeting)?;
        }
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
        match speaker {
            Speaker::Du => self.mic.samples(),
            Speaker::Gegenüber => self.system.samples(),
        }
    }
    pub fn push(&mut self, speaker: Speaker, pcm: &[i16]) -> Result<()> {
        let (rec, level) = match speaker {
            Speaker::Du => (&mut self.mic, &mut self.mic_level),
            Speaker::Gegenüber => (&mut self.system, &mut self.sys_level),
        };
        rec.write_block(pcm)?;
        *level = rms(pcm);
        Ok(())
    }
    /// Insert silence for packets received after an idle loopback gap; alignment is on a common sample timeline.
    pub fn push_at(&mut self, speaker: Speaker, start_sample: u64, pcm: &[i16]) -> Result<()> {
        let current = self.samples(speaker);
        let mut gap = start_sample.saturating_sub(current);
        let zeros = [0; SAMPLE_RATE as usize];
        while gap > 0 {
            let n = gap.min(zeros.len() as u64) as usize;
            self.push(speaker, &zeros[..n])?;
            gap -= n as u64;
        }
        let overlap = current.saturating_sub(start_sample).min(pcm.len() as u64) as usize;
        self.push(speaker, &pcm[overlap..])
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
        Ok(())
    }
    /// Both WAVs are finalized before calling ASR. Drop on error still leaves the .wav.part recoverable.
    pub fn finish(self, engine: Option<&SharedEngine>) -> Result<Meeting> {
        let Self {
            store,
            mut meeting,
            mic,
            system,
            ..
        } = self;
        meeting.duration_sec = mic.seconds().max(system.seconds());
        let mic_result = mic.finish();
        let system_result = system.finish();
        mic_result?;
        system_result?;
        store.save(&meeting)?;
        if let Some(engine) = engine {
            store.transcribe_saved(&meeting.id, engine)
        } else {
            Ok(meeting)
        }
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
            _: &[f32],
            _: u32,
        ) -> std::result::Result<String, tell_core::asr::AsrError> {
            Ok("Projekt Besprechung".into())
        }
    }
    #[test]
    fn dual_track_and_privacy() {
        let tmp = tempfile::tempdir().unwrap();
        let store = MeetingStore::new(tmp.path());
        let mut s = MeetingSession::start(
            store.clone(),
            MeetingPrivacy::Local,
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
        assert!(m.to_markdown().contains("Entscheidung"));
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
            MeetingPrivacy::Standard,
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
        assert!(!partial.finished);
        assert_eq!(partial.segments.len(), 1);
        assert_eq!(partial.segments[0].text, "Erster Teil");
        let engine: SharedEngine = std::sync::Arc::new(Engine);
        let completed = store.transcribe_saved(&id, &engine).unwrap();
        assert_eq!(completed.segments.len(), 2);
        assert_eq!(completed.segments[0].text, "Erster Teil");
        assert_eq!(completed.segments[1].ts_sec, 30.);
        assert!(completed.finished);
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
            MeetingPrivacy::Local,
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
            MeetingPrivacy::Standard,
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
