use super::{
    tsb1::hex,
    wire::{
        decode, encode, word, Kind, Record, RecordKey, SharedProfile, WireMeeting, WireSnippet,
    },
};
use crate::{
    durable_write, library_lock,
    meetings::{Status, Store},
    Result,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};
use tell_core::{
    glossary::heard_key,
    snippets::{Snippet, SnippetFile, FORMAT_NAME},
};

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Glossary {
    #[serde(skip_serializing_if = "Option::is_none")]
    terms: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    aliases: Option<BTreeMap<String, String>>,
    #[serde(flatten)]
    other: BTreeMap<String, Value>,
}

pub(super) struct Live {
    pub data: String,
    pub profile: Option<SharedProfile>,
}

impl Live {
    fn plain(bytes: &str) -> Self {
        Self {
            data: STANDARD.encode(bytes),
            profile: None,
        }
    }
    fn digest(&self) -> String {
        hex(&Sha256::digest(self.data.as_bytes()))
    }
}

#[derive(Serialize, Deserialize)]
pub(super) struct Before {
    pub key: RecordKey,
    digest: Option<String>,
}

pub(super) struct Local {
    pub entries: BTreeMap<RecordKey, Live>,
    blocked: BTreeSet<String>,
    deleted: BTreeSet<String>,
    glossary: Glossary,
    snippets: SnippetFile,
}

// Treating a damaged library as an empty one would publish mass deletions.
fn read<T: DeserializeOwned>(path: &Path) -> Result<Option<T>> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|_| "storage"),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err("storage"),
    }
}

impl Local {
    pub fn read(home: &Path) -> Result<Self> {
        let data = home.join("data");
        let glossary = read::<Glossary>(&data.join("glossary.json"))?.unwrap_or_default();
        let snippets = read::<SnippetFile>(&data.join("snippets.json"))?.unwrap_or_default();
        if snippets.format != FORMAT_NAME || snippets.version != 1 {
            return Err("storage");
        }
        let mut entries = BTreeMap::new();
        let inventory = Store::new(home).inventory()?;
        let mut blocked = inventory.local_ids;
        let mut deleted = BTreeSet::new();
        for m in inventory.meetings {
            if m.protected() || !matches!(m.status, Status::Complete | Status::Deleted) {
                blocked.insert(m.id);
            } else if m.status == Status::Deleted {
                deleted.insert(m.id);
            } else {
                let wire = WireMeeting::from_local(m)?;
                let item = Live {
                    data: encode(&wire)?,
                    profile: Some(wire.profile),
                };
                entries.insert(RecordKey::new(Kind::Meeting, wire.id), item);
            }
        }
        for term in glossary.terms.iter().flatten() {
            entries
                .entry(RecordKey::new(Kind::GlossaryTerm, heard_key(term)))
                .or_insert_with(|| Live::plain(term));
        }
        for (heard, fixed) in glossary.aliases.iter().flatten() {
            entries.insert(
                RecordKey::new(Kind::GlossaryAlias, heard),
                Live::plain(fixed),
            );
        }
        for s in snippets.snippets.iter().filter(|s| !s.deleted) {
            let wire = WireSnippet {
                id: s.id.clone(),
                trigger: s.trigger.clone(),
                text: s.text.clone(),
                updated: s.updated,
            };
            let live = Live {
                data: encode(&wire)?,
                profile: None,
            };
            if entries
                .insert(RecordKey::new(Kind::Snippet, &s.id), live)
                .is_some()
            {
                return Err("storage");
            }
        }
        Ok(Self {
            entries,
            blocked,
            deleted,
            glossary,
            snippets,
        })
    }

    pub fn blocks(&self, k: &RecordKey) -> bool {
        k.meeting_id().is_some_and(|id| self.blocked.contains(id))
    }

    /// The last word before the first byte of these records leaves: every
    /// meeting in there is still a finished standard meeting without a lock, and
    /// still what was packed. Reads the library again, and refuses if it cannot.
    pub fn releases(home: &Path, records: &[Record]) -> bool {
        let Ok(_lock) = library_lock(home) else {
            return false;
        };
        let Ok(local) = Self::read(home) else {
            return false;
        };
        records.iter().all(|r| {
            let Some(id) = r.key.meeting_id() else {
                return true;
            };
            let Some(packed) = &r.payload else {
                return !local.blocks(&r.key);
            };
            !local.blocks(&r.key)
                && !local.deleted.contains(id)
                && (r.key.kind != Kind::Meeting
                    || local.entries.get(&r.key).map(|m| &m.data) == Some(packed))
        })
    }

    pub fn deletion(&self, k: &RecordKey) -> Result<bool> {
        match k.kind {
            Kind::Document | Kind::Dictation => Ok(false),
            Kind::MeetingNote => Ok(k.meeting_id().is_some_and(|id| self.deleted.contains(id))),
            Kind::Meeting if self.deleted.contains(&k.id) => Ok(true),
            Kind::Snippet
                if self
                    .snippets
                    .snippets
                    .iter()
                    .any(|s| s.deleted && s.id == k.id) =>
            {
                Ok(true)
            }
            Kind::GlossaryTerm if self.glossary.terms.is_some() => Ok(true),
            Kind::GlossaryAlias if self.glossary.aliases.is_some() => Ok(true),
            _ => Err("storage"),
        }
    }

    pub fn changes(&self, records: &BTreeMap<RecordKey, Record>) -> Vec<Before> {
        let keys: BTreeSet<_> = self.entries.keys().chain(records.keys()).collect();
        keys.into_iter()
            .filter(|k| !k.kind.merges_text() && !self.blocks(k))
            .filter_map(|k| {
                let current = self.entries.get(k);
                let desired = records.get(k).and_then(|r| r.payload.as_ref());
                (current.map(|item| &item.data) != desired).then(|| Before {
                    key: k.clone(),
                    digest: current.map(Live::digest),
                })
            })
            .collect()
    }

    // Replaying the journal is safe after any individual atomic file write.
    // If a user edited a value in the meantime, the next capture records it.
    pub fn apply(
        mut self,
        home: &Path,
        before: &[Before],
        records: &BTreeMap<RecordKey, Record>,
    ) -> Result<()> {
        let (mut words_dirty, mut snippets_dirty) = (false, false);
        let store = Store::new(home);
        for change in before {
            let k = &change.key;
            if self.blocks(k) || self.entries.get(k).map(Live::digest) != change.digest {
                continue;
            }
            let r = records.get(k);
            let payload = r.and_then(|r| r.payload.as_deref());
            match k.kind {
                Kind::GlossaryTerm => {
                    let terms = self.glossary.terms.get_or_insert_default();
                    terms.retain(|t| heard_key(t) != k.id);
                    if let Some(data) = payload {
                        terms.push(word(data)?);
                    }
                    words_dirty = true;
                }
                Kind::GlossaryAlias => {
                    let aliases = self.glossary.aliases.get_or_insert_default();
                    if let Some(data) = payload {
                        aliases.insert(k.id.clone(), word(data)?);
                    } else {
                        aliases.remove(&k.id);
                    }
                    words_dirty = true;
                }
                Kind::Snippet => {
                    let all = &mut self.snippets.snippets;
                    let old = all.iter().position(|s| s.id == k.id).map(|i| all.remove(i));
                    let device = r.map(|r| r.version.device.clone()).unwrap_or_default();
                    let rev = old.as_ref().map_or(1, |s| s.rev.saturating_add(1));
                    if let Some(data) = payload {
                        let s: WireSnippet = decode(data)?;
                        all.push(Snippet {
                            id: s.id,
                            trigger: s.trigger,
                            text: s.text,
                            updated: s.updated,
                            rev,
                            device,
                            deleted: false,
                        });
                    } else if let Some(s) = old {
                        all.push(Snippet {
                            rev,
                            device,
                            deleted: true,
                            ..s
                        });
                    }
                    snippets_dirty = true;
                }
                Kind::Meeting => {
                    if let Some(data) = payload {
                        store.save(&decode::<WireMeeting>(data)?.into_local()?)?;
                    } else if let Some(old) = store.read(&k.id)? {
                        store.forget(old, false)?;
                    }
                }
                Kind::MeetingNote | Kind::Document | Kind::Dictation => {}
            }
        }
        if words_dirty {
            durable_write(
                &home.join("data/glossary.json"),
                &serde_json::to_vec(&self.glossary).map_err(|_| "storage")?,
            )?;
        }
        if snippets_dirty {
            durable_write(
                &home.join("data/snippets.json"),
                &serde_json::to_vec(&self.snippets).map_err(|_| "storage")?,
            )?;
        }
        Ok(())
    }
}
