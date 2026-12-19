//! One app-private PCM stream per meeting. The file length is the capture clock,
//! including after a process death between two metadata writes.
use super::{durable_write, now, AsrEngine, Capture, Result, Tell};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions, TryLockError};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use tell_core::{
    asr::{transcribe_long, MIN_DECODE_SAMPLES},
    fsutil::{ensure_private_dir, uuid_v4},
    wav,
};

const RATE: u64 = 16_000;
const CHUNK: u64 = 30 * RATE;

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum Profile {
    #[default]
    #[serde(alias = "Lokal", alias = "local")]
    Lokal,
    #[serde(alias = "POINT")]
    Point,
    #[serde(alias = "Kunde")]
    Kunde,
    #[serde(alias = "Privat")]
    Privat,
    #[serde(alias = "GenAI")]
    Genai,
}

impl Profile {
    fn is_local(self) -> bool {
        !matches!(self, Profile::Privat | Profile::Genai)
    }
}

#[derive(Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Consent {
    Verbal,
    Chat,
    Invitation,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", deny_unknown_fields)]
pub enum Command {
    MeetingStart {
        #[serde(default)]
        title: String,
        #[serde(default, alias = "privacyProfile")]
        privacy_profile: Profile,
        #[serde(default, alias = "localOnly")]
        local_only: bool,
        consent: Consent,
    },
    MeetingMark {
        id: String,
        #[serde(default)]
        text: String,
    },
    MeetingPause {
        id: String,
    },
    MeetingResume {
        id: String,
    },
    MeetingStop {
        id: String,
    },
    MeetingTranscribe {
        id: String,
    },
    MeetingList {},
    MeetingDetail {
        id: String,
    },
    MeetingDelete {
        id: String,
    },
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub(super) enum Status {
    Recording,
    Interrupted,
    Paused,
    Stopped,
    Complete,
    Deleted,
}

#[derive(Serialize, Deserialize, Clone)]
pub(super) struct Segment {
    pub index: usize,
    pub start: f64,
    pub end: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub speaker: Option<String>,
    pub text: String,
}

#[derive(Serialize, Deserialize, Clone)]
pub(super) struct Marker {
    pub kind: String,
    pub t: f64,
    pub detail: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Meeting {
    pub id: String,
    pub title: String,
    pub started: f64,
    pub privacy_profile: Profile,
    pub local_only: bool,
    pub status: Status,
    pub duration_sec: f64,
    pub segments: Vec<Segment>,
    pub markers: Vec<Marker>,
    pub consent: Option<Consent>,
    pub decoded_samples: u64,
    pub partial_text: Option<String>,
    pub imported_meta: Option<String>,
}

impl Meeting {
    pub fn protected(&self) -> bool {
        self.local_only || self.privacy_profile.is_local()
    }

    fn summary(&self) -> Value {
        json!({
            "id":self.id, "title":self.title, "started":self.started,
            "privacy_profile":self.privacy_profile, "local_only":self.protected(),
            "status":self.status, "duration_sec":self.duration_sec,
            "segment_count":self.segments.len(), "marker_count":self.markers.len()
        })
    }

    fn detail(&self) -> Value {
        let mut detail = self.summary();
        detail["consent"] = json!(self.consent);
        detail["segments"] = json!(self.segments);
        detail["markers"] = json!(self.markers);
        detail["partial_text"] = json!(self.partial_text);
        detail
    }
}

pub(super) fn valid_id(id: &str) -> bool {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return false;
    }
    // Keep meeting IDs usable as file names on every desktop peer.
    let up = id.to_ascii_uppercase();
    !matches!(
        up.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN" | "CONOUT"
    ) && !matches!(
        up.as_bytes(),
        [b'C', b'O', b'M', b'0'..=b'9'] | [b'L', b'P', b'T', b'0'..=b'9']
    )
}

pub(super) struct Store(PathBuf);

#[derive(Default)]
pub(super) struct Inventory {
    pub meetings: Vec<Meeting>,
    pub local_ids: BTreeSet<String>,
}

impl Store {
    pub fn new(home: &Path) -> Self {
        Self(home.join("data/meetings"))
    }

    fn path(&self, id: &str, extension: &str) -> Result<PathBuf> {
        if !valid_id(id) {
            return Err("meeting");
        }
        Ok(self.0.join(format!("{id}.{extension}")))
    }

    pub fn save(&self, m: &Meeting) -> Result<()> {
        ensure_private_dir(&self.0).map_err(|_| "storage")?;
        // A later metadata rewrite or deletion must never grant sync access.
        // Write the independent lock before accepting the first sample.
        let lock = self.path(&m.id, "local")?;
        match (lock.try_exists().map_err(|_| "storage")?, m.protected()) {
            (false, true) => durable_write(&lock, &[])?,
            (true, false) => return Err("privacy"),
            _ => {}
        }
        durable_write(
            &self.path(&m.id, "json")?,
            &serde_json::to_vec(m).map_err(|_| "storage")?,
        )
    }

    pub fn read(&self, id: &str) -> Result<Option<Meeting>> {
        let bytes = match fs::read(self.path(id, "json")?) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(_) => return Err("storage"),
        };
        let mut meeting: Meeting = serde_json::from_slice(&bytes).map_err(|_| "storage")?;
        if meeting.id != id {
            return Err("storage");
        }
        meeting.local_only |= self
            .path(id, "local")?
            .try_exists()
            .map_err(|_| "storage")?;
        if meeting.status == Status::Recording {
            let file = self.audio(id, false)?;
            let current = samples(&file)?;
            if current < (meeting.duration_sec * RATE as f64).round() as u64 {
                return Err("storage");
            }
            meeting.duration_sec = seconds(current);
            match file.try_lock() {
                Ok(()) => meeting.status = Status::Interrupted,
                Err(TryLockError::WouldBlock) => {}
                Err(_) => return Err("storage"),
            }
        }
        Ok(Some(meeting))
    }

    fn get(&self, id: &str) -> Result<Meeting> {
        self.read(id)?
            .filter(|m| m.status != Status::Deleted)
            .ok_or("meeting")
    }

    pub fn inventory(&self) -> Result<Inventory> {
        let mut inventory = Inventory::default();
        let entries = match fs::read_dir(&self.0) {
            Ok(e) => e,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(inventory),
            Err(_) => return Err("storage"),
        };
        for entry in entries {
            let path = entry.map_err(|_| "storage")?.path();
            let Some(ext @ ("json" | "local")) = path.extension().and_then(|ext| ext.to_str())
            else {
                continue;
            };
            let id = path
                .file_stem()
                .and_then(|id| id.to_str())
                .ok_or("storage")?;
            if ext == "local" {
                inventory.local_ids.insert(id.to_owned());
            } else {
                inventory.meetings.push(self.read(id)?.ok_or("storage")?);
            }
        }
        inventory
            .meetings
            .sort_by(|a, b| b.started.total_cmp(&a.started).then(a.id.cmp(&b.id)));
        Ok(inventory)
    }

    fn audio(&self, id: &str, create: bool) -> Result<File> {
        let mut options = OpenOptions::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        options
            .read(true)
            .write(true)
            .create_new(create)
            .open(self.path(id, "pcm")?)
            .map_err(|_| "storage")
    }

    fn start(
        self,
        title: String,
        privacy_profile: Profile,
        local_only: bool,
        consent: Consent,
    ) -> Result<Session> {
        ensure_private_dir(&self.0).map_err(|_| "storage")?;
        let title = title.trim();
        let m = Meeting {
            id: uuid_v4(),
            title: if title.is_empty() {
                "Meeting".into()
            } else {
                title.into()
            },
            started: now(),
            privacy_profile,
            local_only: local_only || privacy_profile.is_local(),
            status: Status::Recording,
            duration_sec: 0.,
            segments: vec![],
            markers: vec![],
            consent: Some(consent),
            decoded_samples: 0,
            partial_text: None,
            imported_meta: None,
        };
        let file = self.audio(&m.id, true)?;
        file.try_lock().map_err(|_| "busy")?;
        file.sync_all().map_err(|_| "storage")?;
        self.save(&m)?;
        Ok(Session {
            store: self,
            meeting: m,
            file,
            samples: 0,
            scratch: Vec::new(),
        })
    }

    fn acquire(self, id: &str) -> Result<Session> {
        let meeting = self.get(id)?;
        if meeting.consent.is_none() || meeting.status == Status::Complete {
            return Err("meeting");
        }
        let file = self.audio(id, false)?;
        file.try_lock().map_err(|_| "busy")?;
        let samples = samples(&file)?;
        if meeting.decoded_samples > samples
            || samples < (meeting.duration_sec * RATE as f64).round() as u64
        {
            return Err("storage");
        }
        Ok(Session {
            store: self,
            meeting,
            file,
            samples,
            scratch: Vec::new(),
        })
    }

    // Retain a protected ID even after deletion so a peer can never revive it.
    pub fn forget(&self, mut m: Meeting, remove_audio: bool) -> Result<()> {
        if m.status == Status::Recording {
            return Err("busy");
        }
        m.status = Status::Deleted;
        m.title.clear();
        m.segments.clear();
        m.markers.clear();
        m.partial_text = None;
        m.imported_meta = None;
        self.save(&m)?;
        if remove_audio {
            match fs::remove_file(self.path(&m.id, "pcm")?) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(_) => return Err("storage"),
            }
        }
        Ok(())
    }
}

fn seconds(samples: u64) -> f64 {
    samples as f64 / RATE as f64
}

fn samples(file: &File) -> Result<u64> {
    Ok(file.metadata().map_err(|_| "storage")?.len() / 2)
}

// Keep the same five-second search and 100 ms window as tell_core's long
// decoder while reading at most one Parakeet chunk from the spool.
fn cut(pcm: &[i16]) -> usize {
    let window = RATE as usize / 10;
    let energy = |slice: &[i16]| slice.iter().map(|&s| i64::from(s).pow(2)).sum::<i64>();
    let mut end = pcm.len();
    let mut best = energy(&pcm[end - window..]);
    for offset in (window..=5 * RATE as usize).step_by(window / 2) {
        let start = pcm.len() - offset;
        let e = energy(&pcm[start..start + window]);
        if e < best {
            end = start + window / 2;
            best = e;
        }
    }
    end
}

fn quiet(samples: &[f32]) -> bool {
    samples.chunks(RATE as usize / 100).all(|frame| {
        let power = frame.iter().map(|s| s * s).sum::<f32>() / frame.len() as f32;
        power.sqrt() < 0.004
    })
}

pub(super) struct Session {
    store: Store,
    meeting: Meeting,
    file: File,
    samples: u64,
    scratch: Vec<u8>,
}

impl Session {
    pub fn id(&self) -> &str {
        &self.meeting.id
    }

    pub fn append(&mut self, pcm: &[i16]) -> Result<()> {
        self.scratch.clear();
        self.scratch.reserve(pcm.len() * 2);
        for sample in pcm {
            self.scratch.extend_from_slice(&sample.to_le_bytes());
        }
        let result = wav::write_all_at(&self.file, &self.scratch, self.samples * 2)
            .and_then(|_| self.file.sync_data());
        if result.is_err() {
            self.samples = samples(&self.file)?;
            return Err("storage");
        }
        self.samples += pcm.len() as u64;
        Ok(())
    }

    fn mark(&mut self, text: String) -> Result<Value> {
        let marker = Marker {
            kind: "highlight".into(),
            t: seconds(self.samples),
            detail: text,
        };
        self.meeting.markers.push(marker);
        self.meeting.duration_sec = seconds(self.samples);
        if let Err(e) = self.store.save(&self.meeting) {
            self.meeting.markers.pop();
            return Err(e);
        }
        Ok(self.meeting.detail())
    }

    fn set_status(&mut self, status: Status) -> Result<()> {
        self.file.sync_data().map_err(|_| "storage")?;
        let previous = self.meeting.status;
        self.meeting.status = status;
        self.meeting.duration_sec = seconds(self.samples);
        if let Err(e) = self.store.save(&self.meeting) {
            self.meeting.status = previous;
            return Err(e);
        }
        Ok(())
    }

    fn transcribe(&mut self, engine: &dyn AsrEngine) -> Result<Value> {
        let m = &mut self.meeting;
        while m.decoded_samples < self.samples {
            let start = m.decoded_samples;
            let left = self.samples - start;
            // Keep the last part long enough for Parakeet, even at a chunk boundary.
            let count = if left > CHUNK {
                CHUNK.min(left - MIN_DECODE_SAMPLES as u64)
            } else {
                left
            };
            let mut bytes = vec![0; count as usize * 2];
            self.file
                .seek(SeekFrom::Start(start * 2))
                .map_err(|_| "storage")?;
            self.file.read_exact(&mut bytes).map_err(|_| "storage")?;
            let mut pcm: Vec<_> = bytes
                .as_chunks::<2>()
                .0
                .iter()
                .copied()
                .map(i16::from_le_bytes)
                .collect();
            if left > CHUNK {
                pcm.truncate(cut(&pcm));
            }
            let count = pcm.len() as u64;
            if pcm.iter().any(|&s| s != 0) {
                let samples = wav::to_f32(&pcm);
                match transcribe_long(engine, &samples, RATE as u32) {
                    Ok(text) if !text.trim().is_empty() => m.segments.push(Segment {
                        index: m.segments.len(),
                        start: seconds(start),
                        end: seconds(start + count),
                        speaker: Some("room".into()),
                        text,
                    }),
                    Ok(_) if quiet(&samples) => {}
                    Ok(_) => return Err("empty"),
                    Err(error) => {
                        if let Some(text) = error.partial_text().filter(|s| !s.trim().is_empty()) {
                            m.partial_text = Some(text.into());
                            self.store.save(m)?;
                        }
                        return Err("asr");
                    }
                };
            }
            m.decoded_samples += count;
            m.partial_text = None;
            self.store.save(m)?;
        }
        if m.segments.is_empty() {
            m.decoded_samples = 0;
            self.store.save(m)?;
            return Err("empty");
        }
        self.set_status(Status::Complete)?;
        Ok(self.meeting.detail())
    }
}

impl Tell {
    pub(super) fn meeting<'a>(
        &mut self,
        command: Command,
        engine: impl FnOnce(&Path) -> Result<&'a dyn AsrEngine>,
    ) -> Result<Value> {
        use Command::*;
        let store = Store::new(&self.home);
        match command {
            MeetingList {} => {
                let meetings = store
                    .inventory()?
                    .meetings
                    .iter()
                    .filter(|m| m.status != Status::Deleted)
                    .map(Meeting::summary)
                    .collect::<Vec<_>>();
                Ok(json!({"meetings": meetings}))
            }
            MeetingDetail { id } => Ok(store.get(&id)?.detail()),
            MeetingStart {
                title,
                privacy_profile,
                local_only,
                consent,
            } => {
                if self.active.is_some() {
                    return Err("busy");
                }
                let session = store.start(title, privacy_profile, local_only, consent)?;
                Ok(self.take_meeting(session))
            }
            MeetingResume { id } => {
                if self.active.is_some() {
                    return Err("busy");
                }
                let mut session = store.acquire(&id)?;
                session.set_status(Status::Recording)?;
                Ok(self.take_meeting(session))
            }
            MeetingMark { id, text } => match &mut self.active {
                Some(Capture::Meeting(session)) if session.id() == id => session.mark(text),
                _ => Err("session"),
            },
            MeetingStop { ref id } | MeetingPause { ref id } => {
                let status = if matches!(command, MeetingPause { .. }) {
                    Status::Paused
                } else {
                    Status::Stopped
                };
                match &mut self.active {
                    Some(Capture::Meeting(session)) if session.id() == id => {
                        session.set_status(status)?;
                        let response = session.meeting.detail();
                        self.active = None;
                        Ok(response)
                    }
                    None if status == Status::Stopped => {
                        let mut session = store.acquire(id)?;
                        session.set_status(status)?;
                        Ok(session.meeting.detail())
                    }
                    _ => Err("session"),
                }
            }
            MeetingTranscribe { id } => {
                if self.active.is_some() {
                    return Err("busy");
                }
                let m = store.get(&id)?;
                if m.status == Status::Complete {
                    return Ok(m.detail());
                }
                let mut session = store.acquire(&id)?;
                session.set_status(Status::Stopped)?;
                if session.samples < MIN_DECODE_SAMPLES as u64 {
                    return Err("empty");
                }
                session.transcribe(engine(&self.home.join("parakeet"))?)
            }
            MeetingDelete { id } => {
                let m = store.read(&id)?.ok_or("meeting")?;
                store.forget(m, true)?;
                Ok(json!({}))
            }
        }
    }

    fn take_meeting(&mut self, session: Session) -> Value {
        let result = session.meeting.detail();
        self.active = Some(Capture::Meeting(Box::new(session)));
        result
    }
}
