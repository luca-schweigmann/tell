//! One app-private PCM stream per meeting. The file length is the capture clock,
//! including after a process death between two metadata writes.
use super::{durable_write, now, AsrEngine, Capture, Job, Result, Step, Tell};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions, TryLockError};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use tell_core::{
    asr::{transcribe_long, MIN_DECODE_SAMPLES},
    fsutil::{ensure_private_dir, uuid_v4},
    history::iso_utc,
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
    MeetingNotes {
        id: String,
    },
    MeetingSetNotes {
        id: String,
        text: String,
    },
    MeetingSetParticipants {
        id: String,
        names: Vec<String>,
    },
    MeetingAddTask {
        id: String,
        text: String,
    },
    MeetingAddDecision {
        id: String,
        text: String,
    },
    MeetingEditItem {
        id: String,
        item: String,
        text: String,
    },
    MeetingCheckTask {
        id: String,
        item: String,
        done: bool,
    },
    MeetingRemoveItem {
        id: String,
        item: String,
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
    /// Where the recording was paused, in samples. No segment runs across one.
    #[serde(default)]
    pub cuts: Vec<u64>,
    /// Non-quiet sections that yielded no text yet, in `[start, end)` samples.
    #[serde(default)]
    pub gaps: Vec<(u64, u64)>,
    pub partial_text: Option<String>,
    pub imported_meta: Option<String>,
}

impl Meeting {
    pub fn protected(&self) -> bool {
        self.local_only || self.privacy_profile.is_local()
    }

    /// Recorded here, finished, and in a profile that may leave the device.
    fn shareable(&self) -> bool {
        !self.protected()
            && self.status == Status::Complete
            && self.consent.is_some()
            && self.imported_meta.is_none()
            && !self.segments.is_empty()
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

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
struct Task {
    id: String,
    text: String,
    done: bool,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
struct Decision {
    id: String,
    text: String,
}

/// What people write around a meeting. It has its own file because a running
/// recording, a transcription and a received sync version each rewrite the
/// metadata as a whole. The sync never reads it, so it stays on this device.
#[derive(Serialize, Deserialize, Default)]
#[serde(deny_unknown_fields, default)]
struct Notes {
    text: String,
    /// None shows the attendees that came with a synced meeting.
    participants: Option<Vec<String>>,
    tasks: Vec<Task>,
    decisions: Vec<Decision>,
}

const MAX_NOTES: usize = 512_000;
const MAX_ITEMS: usize = 1_000;

fn item_text(text: &str) -> Result<String> {
    let text = text.trim();
    if text.is_empty() || text.len() > MAX_NOTES {
        return Err("request");
    }
    Ok(text.into())
}

impl Notes {
    fn edit(&mut self, item: &str, new: String) -> Result<()> {
        let tasks = self.tasks.iter_mut().map(|t| (&t.id, &mut t.text));
        let decisions = self.decisions.iter_mut().map(|d| (&d.id, &mut d.text));
        let (_, text) = tasks
            .chain(decisions)
            .find(|(id, _)| *id == item)
            .ok_or("changed")?;
        *text = new;
        Ok(())
    }

    fn check(&mut self, item: &str, done: bool) -> Result<()> {
        let task = self.tasks.iter_mut().find(|t| t.id == item);
        task.ok_or("changed")?.done = done;
        Ok(())
    }

    fn remove(&mut self, item: &str) {
        self.tasks.retain(|t| t.id != item);
        self.decisions.retain(|d| d.id != item);
    }

    fn valid(&self) -> bool {
        self.text.len() <= MAX_NOTES
            && self.tasks.len() <= MAX_ITEMS
            && self.decisions.len() <= MAX_ITEMS
            && self
                .participants
                .as_ref()
                .is_none_or(|p| p.len() <= MAX_ITEMS)
    }
}

/// A person's name without any address: "Anna <anna@example.org>" is "Anna",
/// a bare address is nobody.
fn compact_name(raw: &str) -> Option<String> {
    let mut plain = String::new();
    let mut inside = false;
    for c in raw.chars() {
        match c {
            '<' => inside = true,
            '>' => {
                inside = false;
                plain.push(' ');
            }
            _ if !inside => plain.push(c),
            _ => {}
        }
    }
    let name = plain
        .split_whitespace()
        .filter(|word| !word.contains('@'))
        .collect::<Vec<_>>()
        .join(" ");
    let name = name.trim_matches(|c: char| c.is_whitespace() || "\"',;:".contains(c));
    (!name.is_empty()).then(|| name.to_owned())
}

/// The people and notes a synced meeting brought along, read-only.
#[derive(Default, Deserialize)]
#[serde(default)]
struct Imported {
    attendees: Vec<ImportedPerson>,
    notes: Vec<ImportedNote>,
}

#[derive(Deserialize)]
struct ImportedPerson {
    #[serde(default)]
    name: String,
}

#[derive(Deserialize)]
struct ImportedNote {
    #[serde(default)]
    text: String,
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

/// What an agent may read about a meeting: the end of it and its transcript.
pub(super) struct Shared {
    pub completed: Value,
    pub transcript: Value,
}

/// `None` unless the meeting is a finished standard meeting right now. Reads
/// the profile and the separate lock file every time.
pub(super) fn shared(home: &Path, id: &str) -> Option<Shared> {
    let m = Store::new(home).read(id).ok()??;
    if !m.shareable() {
        return None;
    }
    let ms = |t: f64| (t * 1000.).round() as i64;
    let segments: Vec<_> = m
        .segments
        .iter()
        .map(|s| {
            json!({"id":format!("s{:03}", s.index + 1), "start_ms":ms(s.start),
                "end_ms":ms(s.end), "channel":"room", "text":s.text})
        })
        .collect();
    Some(Shared {
        completed: json!({
            "title":m.title, "started_at":iso_utc(m.started),
            "ended_at":iso_utc(m.started + m.duration_sec), "segment_count":segments.len()
        }),
        transcript: json!({"title":m.title, "segments":segments}),
    })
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
                Ok(()) => {
                    let _ = file.unlock();
                    meeting.status = Status::Interrupted;
                }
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

    fn notes(&self, id: &str) -> Result<Notes> {
        match fs::read(self.path(id, "notes")?) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "storage"),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Notes::default()),
            Err(_) => Err("storage"),
        }
    }

    fn show_notes(&self, id: &str) -> Result<Value> {
        let m = self.get(id)?;
        let notes = self.notes(id)?;
        // Another device's extra data must not keep a readable meeting closed.
        let imported: Imported = m
            .imported_meta
            .and_then(|meta| serde_json::from_str(&meta).ok())
            .unwrap_or_default();
        let participants = notes.participants.unwrap_or_else(|| {
            let people = imported.attendees.iter();
            people.filter_map(|p| compact_name(&p.name)).collect()
        });
        let synced: Vec<_> = imported
            .notes
            .into_iter()
            .map(|n| n.text)
            .filter(|text| !text.trim().is_empty())
            .collect();
        Ok(json!({
            "id":id, "text":notes.text, "participants":participants,
            "tasks":notes.tasks, "decisions":notes.decisions, "synced_notes":synced
        }))
    }

    fn edit_notes(&self, id: &str, edit: impl FnOnce(&mut Notes) -> Result<()>) -> Result<Value> {
        self.get(id)?;
        let mut notes = self.notes(id)?;
        edit(&mut notes)?;
        if !notes.valid() {
            return Err("request");
        }
        durable_write(
            &self.path(id, "notes")?,
            &serde_json::to_vec(&notes).map_err(|_| "storage")?,
        )?;
        self.show_notes(id)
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

    /// Fails while a recorder or transcription owns the audio. Synced meetings
    /// have none.
    fn exclusive(&self, id: &str) -> Result<Option<AudioLock>> {
        if !self.path(id, "pcm")?.try_exists().map_err(|_| "storage")? {
            return Ok(None);
        }
        let file = self.audio(id, false)?;
        match file.try_lock() {
            Ok(()) => Ok(Some(AudioLock(file))),
            Err(TryLockError::WouldBlock) => Err("busy"),
            Err(_) => Err("storage"),
        }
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
            cuts: vec![],
            gaps: vec![],
            partial_text: None,
            imported_meta: None,
        };
        let file = self.audio(&m.id, true)?;
        file.try_lock().map_err(|_| "busy")?;
        let file = AudioLock(file);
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
        let file = AudioLock(file);
        let samples = samples(&file)?;
        if meeting.decoded_samples > samples
            || samples < (meeting.duration_sec * RATE as f64).round() as u64
            || meeting
                .gaps
                .iter()
                .any(|&(s, e)| s >= e || e > meeting.decoded_samples)
            || meeting.gaps.windows(2).any(|w| w[0].1 > w[1].0)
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
        m.cuts.clear();
        m.gaps.clear();
        m.partial_text = None;
        m.imported_meta = None;
        self.save(&m)?;
        self.remove(&m.id, "notes")?;
        if remove_audio {
            self.remove(&m.id, "pcm")?;
        }
        Ok(())
    }

    fn remove(&self, id: &str, extension: &str) -> Result<()> {
        match fs::remove_file(self.path(id, extension)?) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err("storage"),
            _ => Ok(()),
        }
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

fn format_clock(samples: u64) -> String {
    let total = samples / RATE;
    format!("{:02}:{:02}", total / 60, total % 60)
}

fn gap_summary(gaps: &[(u64, u64)]) -> String {
    let spans: Vec<_> = gaps
        .iter()
        .map(|&(s, e)| format!("{}–{}", format_clock(s), format_clock(e)))
        .collect();
    if spans.len() == 1 {
        format!("Abschnitt ohne Text: {}", spans[0])
    } else {
        format!("Abschnitte ohne Text: {}", spans.join(", "))
    }
}

fn insert_segment(segments: &mut Vec<Segment>, start: u64, end: u64, text: String) {
    segments.push(Segment {
        index: segments.len(),
        start: seconds(start),
        end: seconds(end),
        speaker: Some("room".into()),
        text,
    });
    segments.sort_by(|a, b| a.start.total_cmp(&b.start));
    for (index, segment) in segments.iter_mut().enumerate() {
        segment.index = index;
    }
}

/// Releases `flock` explicitly on drop so a concurrently forked child process
/// (e.g. parallel test spawning a subprocess before `execve`) cannot keep the
/// PCM file locked after `close(fd)`.
struct AudioLock(File);

impl std::ops::Deref for AudioLock {
    type Target = File;
    fn deref(&self) -> &File {
        &self.0
    }
}

impl std::ops::DerefMut for AudioLock {
    fn deref_mut(&mut self) -> &mut File {
        &mut self.0
    }
}

impl Drop for AudioLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

pub(super) struct Session {
    store: Store,
    meeting: Meeting,
    file: AudioLock,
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

    fn read_pcm(&mut self, start: u64, count: u64) -> Result<Vec<i16>> {
        let mut bytes = vec![0; count as usize * 2];
        self.file
            .seek(SeekFrom::Start(start * 2))
            .map_err(|_| "storage")?;
        self.file.read_exact(&mut bytes).map_err(|_| "storage")?;
        Ok(bytes
            .as_chunks::<2>()
            .0
            .iter()
            .copied()
            .map(i16::from_le_bytes)
            .collect())
    }

    pub fn transcribe(&mut self, engine: &dyn AsrEngine) -> Result<Value> {
        let mut i = 0;
        while i < self.meeting.gaps.len() {
            let (start, end) = self.meeting.gaps[i];
            let pcm = self.read_pcm(start, end - start)?;
            if pcm.iter().any(|&s| s != 0) {
                let samples = wav::to_f32(&pcm);
                match transcribe_long(engine, &samples, RATE as u32) {
                    Ok(text) if !text.trim().is_empty() => {
                        insert_segment(&mut self.meeting.segments, start, end, text);
                        self.meeting.gaps.remove(i);
                    }
                    Ok(_) if quiet(&samples) => {
                        self.meeting.gaps.remove(i);
                    }
                    Ok(_) => i += 1,
                    Err(error) => {
                        if let Some(text) = error.partial_text().filter(|s| !s.trim().is_empty()) {
                            self.meeting.partial_text = Some(text.into());
                            self.store.save(&self.meeting)?;
                        }
                        return Err("asr");
                    }
                }
            } else {
                self.meeting.gaps.remove(i);
            }
            self.meeting.partial_text =
                (!self.meeting.gaps.is_empty()).then(|| gap_summary(&self.meeting.gaps));
            self.store.save(&self.meeting)?;
        }

        let min = MIN_DECODE_SAMPLES as u64;
        while self.meeting.decoded_samples < self.samples {
            let start = self.meeting.decoded_samples;
            let next_pause = self
                .meeting
                .cuts
                .iter()
                .copied()
                .find(|&at| at >= start + min && at + min <= self.samples);
            let target_end = next_pause.unwrap_or(self.samples);
            let section_left = target_end - start;
            // Keep the last part before a pause or end long enough for Parakeet.
            let (count, on_pause) = if section_left > CHUNK {
                (CHUNK.min(section_left - min), false)
            } else {
                (section_left, next_pause.is_some())
            };
            let mut pcm = self.read_pcm(start, count)?;
            if section_left > CHUNK && !on_pause {
                pcm.truncate(cut(&pcm));
            }
            let count = pcm.len() as u64;
            if pcm.iter().any(|&s| s != 0) {
                let samples = wav::to_f32(&pcm);
                match transcribe_long(engine, &samples, RATE as u32) {
                    Ok(text) if !text.trim().is_empty() => {
                        insert_segment(&mut self.meeting.segments, start, start + count, text);
                    }
                    Ok(_) if quiet(&samples) => {}
                    Ok(_) => self.meeting.gaps.push((start, start + count)),
                    Err(error) => {
                        if let Some(text) = error.partial_text().filter(|s| !s.trim().is_empty()) {
                            self.meeting.partial_text = Some(text.into());
                            self.store.save(&self.meeting)?;
                        }
                        return Err("asr");
                    }
                };
            }
            self.meeting.decoded_samples += count;
            self.meeting.partial_text = None;
            self.store.save(&self.meeting)?;
        }
        if self.meeting.segments.is_empty() {
            self.meeting.decoded_samples = 0;
            self.meeting.gaps.clear();
            self.meeting.partial_text = None;
            self.store.save(&self.meeting)?;
            return Err("empty");
        }
        if !self.meeting.gaps.is_empty() {
            self.meeting.partial_text = Some(gap_summary(&self.meeting.gaps));
            self.set_status(Status::Stopped)?;
            return Ok(self.meeting.detail());
        }
        self.meeting.partial_text = None;
        self.set_status(Status::Complete)?;
        Ok(self.meeting.detail())
    }
}

impl Tell {
    pub(super) fn meeting(&mut self, command: Command) -> Result<Step> {
        use Command::*;
        let store = Store::new(&self.home);
        let response = match command {
            MeetingTranscribe { id } => {
                if self.active.is_some() {
                    return Err("busy");
                }
                let m = store.get(&id)?;
                if m.status == Status::Complete {
                    return Ok(Step::Done(m.detail()));
                }
                let mut session = store.acquire(&id)?;
                session.set_status(Status::Stopped)?;
                if session.samples < MIN_DECODE_SAMPLES as u64 {
                    return Err("empty");
                }
                return Ok(Step::Transcribe(Job::Meeting(
                    Box::new(session),
                    self.home.clone(),
                )));
            }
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
                        let end = session.samples;
                        let pushed = status == Status::Paused
                            && end > 0
                            && session.meeting.cuts.last() != Some(&end);
                        if pushed {
                            session.meeting.cuts.push(end);
                        }
                        if let Err(e) = session.set_status(status) {
                            if pushed {
                                session.meeting.cuts.pop();
                            }
                            return Err(e);
                        }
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
            MeetingDelete { id } => {
                let m = store.read(&id)?.ok_or("meeting")?;
                // The next saved section would bring a deleted meeting back.
                let _audio = store.exclusive(&id)?;
                store.forget(m, true)?;
                Ok(json!({}))
            }
            MeetingNotes { id } => store.show_notes(&id),
            MeetingSetNotes { id, text } => store.edit_notes(&id, |n| {
                n.text = text;
                Ok(())
            }),
            MeetingSetParticipants { id, names } => store.edit_notes(&id, |n| {
                n.participants = Some(names.iter().filter_map(|p| compact_name(p)).collect());
                Ok(())
            }),
            MeetingAddTask { id, text } => {
                let text = item_text(&text)?;
                store.edit_notes(&id, |n| {
                    n.tasks.push(Task {
                        id: uuid_v4(),
                        text,
                        done: false,
                    });
                    Ok(())
                })
            }
            MeetingAddDecision { id, text } => {
                let text = item_text(&text)?;
                store.edit_notes(&id, |n| {
                    n.decisions.push(Decision {
                        id: uuid_v4(),
                        text,
                    });
                    Ok(())
                })
            }
            MeetingEditItem { id, item, text } => {
                let text = item_text(&text)?;
                store.edit_notes(&id, |n| n.edit(&item, text))
            }
            MeetingCheckTask { id, item, done } => store.edit_notes(&id, |n| n.check(&item, done)),
            MeetingRemoveItem { id, item } => store.edit_notes(&id, |n| {
                n.remove(&item);
                Ok(())
            }),
        };
        response.map(Step::Done)
    }

    fn take_meeting(&mut self, session: Session) -> Value {
        let result = session.meeting.detail();
        self.active = Some(Capture::Meeting(Box::new(session)));
        result
    }
}
