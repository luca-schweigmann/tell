//! The activity and IME share one app-private recorder, glossary and decoder.

#[cfg(target_os = "android")]
mod android;
pub mod meetings;
pub mod sync;
#[cfg(test)]
mod tests;

use serde::Deserialize;
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use tell_core::asr::AsrEngine;
use tell_core::fsutil::{ensure_private_dir, write_atomic};
use tell_core::glossary::{heard_key, valid_term, GlossaryStore, MAX_TERMS};
use tell_core::history;
use tell_core::pipeline::{finish_with_style, PostprocessStyle};
use tell_core::recorder::{DeliverError, RecordingStore, SafeRecorder};
use tell_core::snippets::{self, AddResult, PlaceholderValues, SnippetStore};

type Result<T> = std::result::Result<T, &'static str>;

fn lock_file(path: &Path) -> Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .map_err(|_| "storage")
}

fn library_lock(home: &Path) -> Result<fs::File> {
    let file = lock_file(&home.join("data/library.lock"))?;
    file.lock().map_err(|_| "storage")?;
    Ok(file)
}

fn durable_write(path: &Path, bytes: &[u8]) -> Result<()> {
    write_atomic(path, bytes).map_err(|_| "storage")?;
    #[cfg(unix)]
    fs::File::open(path.parent().ok_or("storage")?)
        .and_then(|d| d.sync_all())
        .map_err(|_| "storage")?;
    Ok(())
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", deny_unknown_fields)]
pub enum Request {
    Library {},
    AddWord {
        word: String,
    },
    RemoveWord {
        word: String,
    },
    SaveSnippet {
        trigger: String,
        text: String,
    },
    RemoveSnippet {
        id: String,
    },
    Correct {
        id: String,
        offset: usize,
        original: String,
        replacement: String,
    },
    Begin {},
    Seal {
        id: String,
        interrupted: bool,
    },
    Decode {
        id: String,
        clean: bool,
    },
    #[serde(untagged)]
    Meeting(meetings::Command),
}

enum Capture {
    Dictation(SafeRecorder),
    Meeting(Box<meetings::Session>),
}

pub struct Tell {
    home: PathBuf,
    recordings: RecordingStore,
    glossary: GlossaryStore,
    snippets: SnippetStore,
    active: Option<Capture>,
}

fn now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs_f64()
}

impl Tell {
    pub fn open(home: &Path) -> Result<Self> {
        let dir = home.join("recordings");
        ensure_private_dir(&dir).map_err(|_| "storage")?;
        ensure_private_dir(&home.join("data")).map_err(|_| "storage")?;
        let recordings = RecordingStore::new(dir);
        recordings.recover().map_err(|_| "storage")?;
        Ok(Self {
            home: home.to_owned(),
            recordings,
            glossary: GlossaryStore::at_home(home),
            snippets: SnippetStore::at_home(home),
            active: None,
        })
    }

    pub fn append(&mut self, id: &str, samples: &[i16]) -> Result<()> {
        match &mut self.active {
            Some(Capture::Dictation(rec)) if rec.id() == id => {
                rec.write_block(samples).map_err(|_| "storage")
            }
            Some(Capture::Meeting(session)) if session.id() == id => session.append(samples),
            _ => Err("session"),
        }
    }

    pub fn request<'a>(
        &mut self,
        request: Request,
        engine: impl FnOnce(&Path) -> Result<&'a dyn AsrEngine>,
    ) -> Result<Value> {
        let _library = match &request {
            Request::Begin {} | Request::Seal { .. } | Request::Decode { .. } => None,
            _ => Some(library_lock(&self.home)?),
        };
        match request {
            Request::Meeting(command) => return self.meeting(command, engine),
            Request::Library {} => return self.library(),
            Request::AddWord { word } => {
                if !self.glossary.add_term(&word) {
                    return Err("word");
                }
            }
            Request::RemoveWord { word } => {
                if !self.glossary.remove_term(&word) {
                    return Err("word");
                }
            }
            Request::SaveSnippet { trigger, text } => {
                if let AddResult::Invalid(_) = self.snippets.upsert(&trigger, &text, now()) {
                    return Err("snippet");
                }
            }
            Request::RemoveSnippet { id } => {
                if !self.snippets.remove(&id, now()) {
                    return Err("snippet");
                }
            }
            Request::Correct {
                id,
                offset,
                original,
                replacement,
            } => {
                self.correct(&id, offset, &original, replacement.trim())?;
            }
            Request::Begin {} => {
                if self.active.is_some() {
                    return Err("busy");
                }
                let recorder = self.recordings.start(16_000).map_err(|_| "storage")?;
                let response = json!({"id": recorder.id()});
                self.active = Some(Capture::Dictation(recorder));
                return Ok(response);
            }
            Request::Seal { id, interrupted } => {
                let Some(Capture::Dictation(mut recorder)) = self
                    .active
                    .take_if(|active| matches!(active, Capture::Dictation(rec) if rec.id() == id))
                else {
                    return Err("session");
                };
                if recorder.samples() == 0 {
                    recorder.discard();
                    return Err("empty");
                }
                if interrupted {
                    recorder.mark_partial();
                }
                let rec = recorder.finish().map_err(|_| "storage")?;
                return Ok(json!({"id": rec.id}));
            }
            Request::Decode { id, clean } => {
                if self.active.is_some() {
                    return Err("busy");
                }
                let pending = self
                    .recordings
                    .pending()
                    .into_iter()
                    .find(|p| p.id == id)
                    .ok_or("session")?;
                let recording = self.recordings.open(&pending).map_err(|_| "storage")?;
                let engine = engine(&self.home.join("parakeet"))?;
                let glossary = self.glossary.load();
                let snippets = self.snippets.active();
                let style = if clean {
                    PostprocessStyle::Auto
                } else {
                    PostprocessStyle::Light
                };
                let values = PlaceholderValues::now();
                let post = |raw: &str| {
                    finish_with_style(
                        raw,
                        &glossary,
                        &snippets,
                        &[],
                        &|s| snippets::fill_placeholders(s, &values),
                        style,
                    )
                    .text
                };
                let text = self
                    .recordings
                    .transcribe_only(&recording, engine, &post)
                    .map_err(|error| match error {
                        DeliverError::NothingRecognized { .. } => "empty",
                        DeliverError::Asr { .. } | DeliverError::Stuck { .. } => "asr",
                        _ => "storage",
                    })?;
                self.recordings
                    .mark_done(&recording)
                    .map_err(|_| "storage")?;
                return Ok(json!({"id": id, "text": text}));
            }
        }
        Ok(json!({}))
    }

    fn library(&self) -> Result<Value> {
        let dir = self.recordings.dir();
        let mut ids = Vec::new();
        for entry in fs::read_dir(dir).map_err(|_| "storage")? {
            let name = entry.map_err(|_| "storage")?.file_name();
            if let Some(id) = name
                .to_str()
                .and_then(|name| name.strip_suffix(".txt"))
                .filter(|id| valid_id(id))
            {
                ids.push(id.to_owned());
            }
        }
        ids.sort_unstable_by(|a, b| b.cmp(a));
        let entries: Vec<_> = ids
            .iter()
            .take(history::MAX_SCANNED)
            .filter_map(|id| history::read_row(dir, id, None))
            .map(|row| json!({"id": row.id, "text": row.text}))
            .collect();
        let pending: Vec<_> = self
            .recordings
            .pending()
            .iter()
            .filter(|p| p.text.is_none())
            .map(|p| json!({"id": p.id, "seconds": p.seconds}))
            .collect();
        let glossary = self.glossary.load();
        let snippets: Vec<_> = self
            .snippets
            .active()
            .into_iter()
            .map(|s| json!({"id":s.id, "trigger":s.trigger, "text":s.text}))
            .collect();
        Ok(
            json!({"entries": entries, "pending": pending, "words": glossary.terms, "aliases": glossary.aliases, "snippets":snippets}),
        )
    }

    fn correct(&self, id: &str, offset: usize, original: &str, replacement: &str) -> Result<()> {
        let heard = heard_key(original);
        if !valid_id(id)
            || !valid_term(&heard)
            || !valid_term(replacement)
            || original == replacement
        {
            return Err("word");
        }
        let dir = self.recordings.dir();
        let row = history::read_row(dir, id, None).ok_or("session")?;
        // Android text offsets are UTF-16 units. Only the tapped occurrence may change.
        let target = snippets::tokens(&row.text)
            .into_iter()
            .find(|t| {
                &row.text[t.range.clone()] == original
                    && row.text[..t.range.start].encode_utf16().count() == offset
            })
            .ok_or("changed")?;
        let before = self.glossary.load();
        let known = before.terms.iter().any(|s| s == replacement);
        if !known && before.terms.len() >= MAX_TERMS {
            return Err("word");
        }
        let mut updated = row.text.clone();
        updated.replace_range(target.range, replacement);
        let path = dir.join(format!("{id}.txt"));
        write_atomic(&path, updated.as_bytes()).map_err(|_| "storage")?;
        let saved = if heard == replacement {
            known || self.glossary.add_term(replacement)
        } else {
            self.glossary.set_alias(original, replacement)
        };
        if !saved {
            write_atomic(&path, row.text.as_bytes()).map_err(|_| "storage")?;
            return Err("storage");
        }
        Ok(())
    }
}

fn valid_id(id: &str) -> bool {
    id.starts_with("rec-")
        && id.len() <= 128
        && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}
