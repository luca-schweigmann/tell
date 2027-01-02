//! Dictation profiles, incognito and undoable learning.
//!
//! `profiles.json` holds the same changes as `ProfileStore` in TellSync, so the
//! `profiles-v1` vault exchanges them as they are.
use super::outcome::{Languages, AUTO, OFFERED};
use super::{durable_write, library_lock, valid_id, Result, Step, Tell};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use tell_core::asr::{transcribe_long, AsrEngine};
use tell_core::fsutil::{short_id, uuid_v4};
use tell_core::glossary::{heard_key, valid_term, GlossaryData, GlossaryStore, MAX_TERMS};
use tell_core::pipeline::{finish_with, FinishOptions, PostprocessStyle};
use tell_core::snippets::{self, PlaceholderValues, SnippetStore};
use tell_core::{history, learning, postprocess, swift_json};

const MAX_CHANGE: usize = 64_000;
const MAX_LESSONS: usize = 8;
/// One hour of 16 kHz speech, about 115 MB. Incognito audio has no other home.
const MAX_PRIVATE_SAMPLES: usize = 60 * 60 * 16_000;

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase", deny_unknown_fields)]
pub enum Command {
    Dictation {},
    #[serde(rename_all = "camelCase")]
    SetDefaults {
        fillers_off: bool,
        self_correction: bool,
    },
    /// `auto`, one language or several: `de,en`.
    SetLanguages {
        languages: String,
    },
    SetIncognito {
        on: bool,
    },
    SelectProfile {
        id: Option<String>,
    },
    #[serde(rename_all = "camelCase")]
    SaveProfile {
        id: Option<String>,
        name: String,
        fillers_off: bool,
        formatting: bool,
        self_correction: bool,
        vocabulary: Vec<String>,
    },
    RemoveProfile {
        id: String,
    },
    /// The text field right after inserting dictation `id`, and as the user left it.
    Learn {
        id: String,
        baseline: String,
        current: String,
    },
    UndoLearning {
        id: String,
    },
    /// Deletes a saved recording that never became text.
    Discard {
        id: String,
    },
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<Option<T>> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|_| "storage"),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(_) => Err("storage"),
    }
}

fn write_json(path: &Path, value: &impl Serialize) -> Result<()> {
    durable_write(path, &serde_json::to_vec(value).map_err(|_| "storage")?)
}

/// How one dictation is written. Frozen when its recording starts.
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct Voice {
    pub fillers_off: bool,
    formatting: bool,
    self_correction: bool,
    /// Replaces the dictionary unless empty.
    vocabulary_set: Vec<String>,
}

impl Default for Voice {
    fn default() -> Self {
        Self {
            fillers_off: true,
            formatting: true,
            self_correction: true,
            vocabulary_set: Vec::new(),
        }
    }
}

impl Voice {
    pub fn finish(&self, raw: &str, home: &Path) -> String {
        if !self.formatting {
            return if self.fillers_off {
                postprocess::strip_fillers(raw)
            } else {
                raw.trim().into()
            };
        }
        let glossary = if self.vocabulary_set.is_empty() {
            GlossaryStore::at_home(home).load()
        } else {
            GlossaryData {
                terms: self.vocabulary_set.clone(),
                aliases: BTreeMap::new(),
            }
        };
        let options = FinishOptions {
            style: if self.fillers_off {
                PostprocessStyle::Auto
            } else {
                PostprocessStyle::Light
            },
            self_correction: self.self_correction,
            ..FinishOptions::default()
        };
        // The shared pipeline corrects only in Auto. Here both switches are independent.
        let corrected = (self.self_correction && !self.fillers_off)
            .then(|| postprocess::self_correct(raw, &glossary.terms))
            .flatten();
        let values = PlaceholderValues::now();
        finish_with(
            corrected.as_deref().unwrap_or(raw),
            &glossary,
            &SnippetStore::at_home(home).active(),
            &[],
            &|s| snippets::fill_placeholders(s, &values),
            &options,
        )
        .text
    }

    /// Survives a crash and a later retry, and a recorder renaming `id` to `id-teil`.
    fn path(recordings: &Path, id: &str) -> PathBuf {
        let base: Vec<_> = id.split('-').take(4).collect();
        recordings.join(format!("{}.profile.json", base.join("-")))
    }

    pub fn freeze(&self, recordings: &Path, id: &str) -> Result<()> {
        write_json(&Self::path(recordings, id), self)
    }

    /// Recordings made before profiles existed have no frozen settings.
    pub fn frozen(recordings: &Path, id: &str, home: &Path) -> Self {
        match read_json(&Self::path(recordings, id)) {
            Ok(Some(voice)) => voice,
            _ => Settings::load(home).defaults,
        }
    }

    pub fn thaw(recordings: &Path, id: &str) {
        let _ = fs::remove_file(Self::path(recordings, id));
    }
}

#[derive(Serialize, Deserialize)]
struct Profile {
    id: String,
    name: String,
    #[serde(flatten)]
    voice: Voice,
    /// Fields only other devices use. `DictationProfile` in TellCore requires them.
    #[serde(flatten)]
    other: Map<String, Value>,
}

/// The names of `Engine` and `DeliveryAction` in TellCore.
const ENGINES: [&str; 4] = ["standard", "parakeet", "cohere", "appleSpeech"];
const DELIVERIES: [&str; 4] = [
    "pasteAndCopy",
    "clipboardOnly",
    "webhookEvent",
    "localCommand",
];

/// What `DictationProfile` in TellCore needs to read a profile. Every field
/// except `hotkey` is required there, and an unknown name fails the whole change.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
#[allow(dead_code)] // Reading them is the check.
struct Portable {
    stt_engine: String,
    language: String,
    vocabulary_set: Vec<String>,
    fillers_off: bool,
    formatting: bool,
    #[serde(rename = "bundleIDs")]
    bundle_ids: Vec<String>,
    domains: Vec<String>,
    hotkey: Option<i64>,
    delivery: String,
}

impl Portable {
    fn known(&self) -> bool {
        ENGINES.contains(&self.stt_engine.as_str()) && DELIVERIES.contains(&self.delivery.as_str())
    }
}

/// The newest state of one profile. Without `profile` it is deleted.
#[derive(Serialize, Deserialize)]
struct Change {
    id: String,
    revision: u64,
    operation: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    profile: Option<Profile>,
}

fn profiles_path(home: &Path) -> PathBuf {
    home.join("data/profiles.json")
}

fn changes(home: &Path) -> Result<Vec<Change>> {
    Ok(read_json(&profiles_path(home))?.unwrap_or_default())
}

fn change_profile(home: &Path, id: String, profile: Option<Profile>) -> Result<()> {
    let mut all = changes(home)?;
    let old = all.iter().position(|c| c.id == id).map(|i| all.remove(i));
    let revision = old.map_or(0, |c| c.revision);
    if revision >= u64::MAX - 1 {
        return Err("storage");
    }
    let change = Change {
        id,
        revision: revision + 1,
        operation: uuid_v4().to_uppercase(),
        profile,
    };
    if serde_json::to_vec(&change).map_err(|_| "storage")?.len() > MAX_CHANGE {
        return Err("profile");
    }
    all.push(change);
    write_json(&profiles_path(home), &all)
}

fn uuid(text: &str) -> Option<String> {
    let valid = text.len() == 36
        && text.bytes().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => b == b'-',
            _ => b.is_ascii_hexdigit(),
        });
    valid.then(|| text.to_ascii_uppercase())
}

impl Change {
    fn parse(bytes: &[u8]) -> Option<Self> {
        #[derive(Deserialize)]
        struct Strict {
            profile: Option<Portable>,
        }
        let strict: Strict = serde_json::from_slice(bytes).ok()?;
        if strict.profile.is_some_and(|p| !p.known()) {
            return None;
        }
        let mut change: Self = serde_json::from_slice(bytes).ok()?;
        change.id = uuid(&change.id)?;
        change.operation = uuid(&change.operation)?;
        if let Some(profile) = &mut change.profile {
            profile.id = uuid(&profile.id)?;
            if profile.id != change.id || profile.name.trim().is_empty() {
                return None;
            }
        }
        let valid = bytes.len() <= MAX_CHANGE && (1..u64::MAX).contains(&change.revision);
        valid.then_some(change)
    }

    /// The same order on every device: revision, then a deletion, then the operation.
    fn wins(&self, other: &Self) -> bool {
        let rank = |c: &Self| (c.revision, c.profile.is_none());
        (rank(self), &self.operation) > (rank(other), &other.operation)
    }
}

/// A received change, and whether it replaced what this device had.
pub(crate) struct Received {
    pub operation: String,
    pub applied: bool,
}

/// `None` if another device wrote something this format does not allow.
pub(crate) fn receive(home: &Path, bytes: &[u8]) -> Result<Option<Received>> {
    let Some(change) = Change::parse(bytes) else {
        return Ok(None);
    };
    let _lock = library_lock(home)?;
    let mut all = changes(home)?;
    let old = all.iter().position(|c| c.id == change.id);
    let applied = old.is_none_or(|i| change.wins(&all[i]));
    let operation = change.operation.clone();
    if applied {
        if let Some(i) = old {
            all.remove(i);
        }
        all.push(change);
        write_json(&profiles_path(home), &all)?;
    }
    Ok(Some(Received { operation, applied }))
}

/// The newest change of every profile under its operation.
pub(crate) fn outgoing(home: &Path) -> Result<Vec<(String, Vec<u8>)>> {
    let encode = |c: Change| {
        let bytes = serde_json::to_vec(&c).map_err(|_| "storage")?;
        Ok((c.operation, bytes))
    };
    changes(home)?.into_iter().map(encode).collect()
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Settings {
    /// Required: a file without it is damaged.
    pub incognito: bool,
    #[serde(default)]
    active: Option<String>,
    #[serde(default)]
    defaults: Voice,
    /// Missing in files of older versions, which had no choice.
    #[serde(default = "automatic")]
    languages: String,
}

fn automatic() -> String {
    AUTO.into()
}

impl Settings {
    fn path(home: &Path) -> PathBuf {
        home.join("data/dictation.json")
    }

    /// Fail closed: settings that exist but cannot be read count as incognito.
    pub fn load(home: &Path) -> Self {
        let file = read_json(&Self::path(home));
        let incognito = file.is_err();
        file.ok().flatten().unwrap_or(Self {
            incognito,
            active: None,
            defaults: Voice::default(),
            languages: automatic(),
        })
    }

    fn save(&self, home: &Path) -> Result<()> {
        write_json(&Self::path(home), self)
    }

    /// The active profile, or the default one if it is gone or unreadable.
    pub fn voice(self, home: &Path) -> Voice {
        changes(home)
            .unwrap_or_default()
            .into_iter()
            .filter(|c| Some(&c.id) == self.active.as_ref())
            .find_map(|c| c.profile)
            .map_or(self.defaults, |p| p.voice)
    }
}

/// The languages a dictation may be in right now. A profile made on another
/// device can name its own. They only add to the choice: this app does not show
/// them, so they must not lock anything out.
pub(crate) fn languages(home: &Path) -> Languages {
    let settings = Settings::load(home);
    let profile = changes(home)
        .unwrap_or_default()
        .into_iter()
        .filter(|c| Some(&c.id) == settings.active.as_ref())
        .find_map(|c| c.profile);
    let own = profile
        .as_ref()
        .and_then(|p| p.other.get("language")?.as_str())
        .unwrap_or(AUTO);
    Languages::parse(&settings.languages).with(&Languages::parse(own))
}

/// Nothing dictated while this is true may be stored, learned or sent anywhere.
pub fn incognito(home: &Path) -> bool {
    Settings::load(home).incognito
}

/// An incognito dictation. It exists only in memory.
pub(crate) struct Private {
    pub id: String,
    voice: Voice,
    samples: Vec<i16>,
}

impl Private {
    pub fn new(voice: Voice) -> Self {
        Self {
            id: format!("private-{}", short_id()),
            voice,
            samples: Vec::new(),
        }
    }

    pub fn append(&mut self, samples: &[i16]) -> Result<()> {
        if self.samples.len() + samples.len() > MAX_PRIVATE_SAMPLES {
            return Err("storage");
        }
        self.samples.extend_from_slice(samples);
        Ok(())
    }

    pub fn is_empty(&self) -> bool {
        self.samples.is_empty()
    }

    pub fn pending(&self) -> Value {
        json!({"id": self.id, "seconds": self.samples.len() as f64 / 16_000.0})
    }
}

/// The last incognito recording until it is text, discarded or replaced.
pub(crate) type PrivateSlot = Arc<Mutex<Option<Private>>>;

pub(crate) fn lock(slot: &PrivateSlot) -> std::sync::MutexGuard<'_, Option<Private>> {
    slot.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn transcribe_private(
    slot: &PrivateSlot,
    id: &str,
    home: &Path,
    clean: bool,
    engine: &dyn AsrEngine,
) -> Result<Value> {
    let (audio, mut voice) = {
        let guard = lock(slot);
        let clip = guard.as_ref().filter(|c| c.id == id).ok_or("session")?;
        let audio: Vec<f32> = clip.samples.iter().map(|s| *s as f32 / 32768.0).collect();
        (audio, clip.voice.clone())
    };
    voice.fillers_off &= clean;
    let raw = transcribe_long(engine, &audio, 16_000).map_err(|_| "asr")?;
    let text = voice.finish(raw.trim(), home);
    if text.trim().is_empty() {
        return Err("empty");
    }
    lock(slot).take_if(|c| c.id == id);
    Ok(json!({"id": id, "text": text, "private": true}))
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Section {
    Terms,
    Aliases,
    Pending,
}

type Entry = (Section, String);

fn entries(bytes: Option<&[u8]>) -> Result<(Map<String, Value>, BTreeMap<Entry, Value>)> {
    let root: Map<String, Value> = match bytes {
        Some(bytes) => serde_json::from_slice(bytes).map_err(|_| "storage")?,
        None => Map::new(),
    };
    let mut all = BTreeMap::new();
    let terms = root.get("terms").and_then(Value::as_array);
    for term in terms.into_iter().flatten().filter_map(Value::as_str) {
        all.insert((Section::Terms, term.into()), Value::Null);
    }
    for (section, name) in [(Section::Aliases, "aliases"), (Section::Pending, "pending")] {
        for (key, value) in root
            .get(name)
            .and_then(Value::as_object)
            .into_iter()
            .flatten()
        {
            all.insert((section, key.clone()), value.clone());
        }
    }
    Ok((root, all))
}

fn terms(entries: &BTreeMap<Entry, Value>) -> BTreeSet<String> {
    let terms = entries.keys().filter(|(s, _)| *s == Section::Terms);
    terms.map(|(_, term)| term.clone()).collect()
}

/// What one correction changed in the dictionary. Lives in memory only.
struct Lesson {
    id: String,
    words: Vec<String>,
    before: Option<Vec<u8>>,
    after: Vec<u8>,
    /// Entries that something newer also stands for, and the lesson it came from.
    kept: Vec<(Entry, Option<String>)>,
}

#[derive(Default)]
pub(crate) struct Lessons(Vec<Lesson>);

impl Lessons {
    /// `entry` was set again after these lessons. Undoing them must not remove it.
    fn keep(&mut self, entry: Entry, by: Option<&str>) {
        for lesson in &mut self.0 {
            lesson.kept.push((entry.clone(), by.map(Into::into)));
        }
    }

    pub fn keep_term(&mut self, term: &str) {
        self.keep((Section::Terms, term.trim().into()), None);
    }

    fn latest(&self) -> Value {
        self.0
            .last()
            .map_or(Value::Null, |l| json!({"id": l.id, "words": l.words}))
    }

    fn undo(&mut self, id: &str, glossary: &Path) -> Result<()> {
        let index = self.0.iter().position(|l| l.id == id).ok_or("undo")?;
        let lesson = &self.0[index];
        let current = read_optional(glossary)?;
        if lesson.kept.is_empty() && current.as_deref() == Some(&lesson.after) {
            match &lesson.before {
                Some(bytes) => durable_write(glossary, bytes)?,
                None => fs::remove_file(glossary).map_err(|_| "storage")?,
            }
        } else {
            durable_write(glossary, &lesson.revert(current.as_deref())?)?;
        }
        self.0.remove(index);
        for lesson in &mut self.0 {
            lesson.kept.retain(|(_, by)| by.as_deref() != Some(id));
        }
        Ok(())
    }
}

impl Lesson {
    /// Takes back exactly what is still as this lesson left it.
    fn revert(&self, current: Option<&[u8]>) -> Result<Vec<u8>> {
        let (_, before) = entries(self.before.as_deref())?;
        let (_, after) = entries(Some(&self.after))?;
        let (mut root, mut now) = entries(current)?;
        let mut removed = Vec::new();
        let known: BTreeSet<String> = terms(&now);
        let gone = |word: &String| terms(&after).contains(word) && !known.contains(word);
        for (entry, value) in &after {
            let kept = self.kept.iter().any(|(e, _)| e == entry);
            if before.get(entry) == Some(value) || now.get(entry) != Some(value) || kept {
                continue;
            }
            match before.get(entry) {
                // The user has since removed the word the old spelling pointed to.
                Some(Value::String(old)) if gone(old) => now.remove(entry),
                Some(old) => now.insert(entry.clone(), old.clone()),
                None => {
                    if entry.0 == Section::Terms {
                        removed.push(entry.1.clone());
                    }
                    now.remove(entry)
                }
            };
        }
        // A newer spelling that points to the word needs the word.
        removed.retain(|term| {
            !now.iter().any(|(entry, value)| {
                before.get(entry) != Some(value)
                    && match entry.0 {
                        Section::Terms => false,
                        Section::Aliases => value.as_str() == Some(term),
                        Section::Pending => entry.1.split('\t').nth(1) == Some(term),
                    }
            })
        });
        if let Some(Value::Array(terms)) = root.get_mut("terms") {
            terms.retain(|t| !t.as_str().is_some_and(|t| removed.iter().any(|r| r == t)));
        }
        for (section, name) in [(Section::Aliases, "aliases"), (Section::Pending, "pending")] {
            if root.contains_key(name) {
                let values: Map<_, _> = now
                    .iter()
                    .filter(|((s, _), _)| *s == section)
                    .map(|((_, key), value)| (key.clone(), value.clone()))
                    .collect();
                root.insert(name.into(), Value::Object(values));
            }
        }
        swift_json::to_vec(&Value::Object(root)).map_err(|_| "storage")
    }
}

fn read_optional(path: &Path) -> Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        // A directory or unreadable file. The write that follows reports it.
        Err(_) => Err("storage"),
    }
}

/// "14" → "15" corrects a fact, not a spelling.
fn only_digits_differ(a: &str, b: &str) -> bool {
    let letters = |s: &str| -> String {
        s.chars()
            .filter(|c| !c.is_numeric())
            .flat_map(char::to_lowercase)
            .collect()
    };
    letters(a) == letters(b)
}

impl Tell {
    /// Runs one dictionary change and remembers how to undo it.
    pub(crate) fn teach(
        &mut self,
        change: impl FnOnce(&GlossaryStore) -> Result<Vec<(String, String)>>,
    ) -> Result<()> {
        let path = self.glossary.path().to_owned();
        let before = read_optional(&path)?;
        let pairs = change(&self.glossary)?;
        let Some(after) = read_optional(&path)?.filter(|_| !pairs.is_empty()) else {
            return Ok(());
        };
        let id = (before.as_ref() != Some(&after)).then(uuid_v4);
        let mut words = Vec::new();
        for (heard, canonical) in pairs {
            let alias = (Section::Aliases, heard_key(&heard));
            self.lessons.keep(alias, id.as_deref());
            let term = (Section::Terms, canonical.clone());
            self.lessons.keep(term, id.as_deref());
            if !words.contains(&canonical) {
                words.push(canonical);
            }
        }
        if let Some(id) = id {
            let kept = Vec::new();
            self.lessons.0.push(Lesson {
                id,
                words,
                before,
                after,
                kept,
            });
            if self.lessons.0.len() > MAX_LESSONS {
                self.lessons.0.remove(0);
            }
        }
        Ok(())
    }

    fn learn(&mut self, id: &str, baseline: &str, current: &str) -> Result<()> {
        if !valid_id(id) || incognito(&self.home) {
            return Err("private");
        }
        let row = history::read_row(self.recordings.dir(), id, None).ok_or("session")?;
        let Some(corrected) = learning::edited_dictation(baseline, &row.text, current) else {
            return Ok(());
        };
        let raw = if row.raw_text.is_empty() {
            &row.text
        } else {
            &row.raw_text
        };
        let changed = learning::changed_words(&row.text, &corrected);
        // As on iOS: with the full stop, the last word would always count as changed.
        let raw = learning::words(raw)
            .iter()
            .map(|word| word.trim_end_matches('.'))
            .collect::<Vec<_>>()
            .join(" ");
        let mut found = learning::extract(&raw, &corrected);
        found.retain(|m| {
            !only_digits_differ(&m.heard, &m.canonical)
                && learning::words(&m.canonical)
                    .iter()
                    .flat_map(|w| w.split('-'))
                    .any(|w| changed.contains(&w.to_lowercase()))
        });
        self.teach(|glossary| {
            let learned = glossary.apply(&found);
            Ok(learned
                .into_iter()
                .map(|l| (l.heard, l.canonical))
                .collect())
        })
    }

    fn dictation(&self) -> Value {
        let settings = Settings::load(&self.home);
        let mut profiles: Vec<_> = changes(&self.home)
            .unwrap_or_default()
            .into_iter()
            .filter_map(|c| c.profile.map(|p| (c.revision, p)))
            .collect();
        profiles.sort_by_cached_key(|(_, p)| (p.name.to_lowercase(), p.id.clone()));
        let active = settings
            .active
            .filter(|id| profiles.iter().any(|(_, p)| p.id == *id));
        let profiles: Vec<_> = profiles
            .iter()
            .map(|(revision, p)| {
                json!({
                    "id": p.id, "name": p.name, "revision": revision,
                    "fillersOff": p.voice.fillers_off, "formatting": p.voice.formatting,
                    "selfCorrection": p.voice.self_correction, "vocabulary": p.voice.vocabulary_set,
                })
            })
            .collect();
        json!({
            "incognito": settings.incognito, "active": active, "profiles": profiles,
            "fillersOff": settings.defaults.fillers_off,
            "selfCorrection": settings.defaults.self_correction,
            "languages": Languages::parse(&settings.languages).stored(),
            "languageOptions": OFFERED,
            "learned": self.lessons.latest(),
        })
    }

    fn save_profile(&self, id: Option<String>, name: &str, voice: Voice) -> Result<String> {
        let name = name.trim();
        if !valid_term(name) {
            return Err("profile");
        }
        let (id, other) = match id {
            Some(id) => {
                let old = changes(&self.home)?
                    .into_iter()
                    .find_map(|c| c.profile.filter(|p| p.id == id))
                    .ok_or("profile")?;
                (id, old.other)
            }
            None => {
                let Value::Object(other) = json!({
                    "sttEngine": "standard", "language": "auto", "bundleIDs": [],
                    "domains": [], "delivery": "pasteAndCopy",
                }) else {
                    return Err("native");
                };
                (uuid_v4().to_uppercase(), other)
            }
        };
        let profile = Profile {
            id: id.clone(),
            name: name.into(),
            voice,
            other,
        };
        change_profile(&self.home, id.clone(), Some(profile))?;
        Ok(id)
    }

    /// Whether a dictation is being recorded or recognized right now.
    fn dictating(&self) -> bool {
        // A running recognition holds the second reference.
        self.active.is_some()
            || Arc::strong_count(&self.recordings) > 1
            || Arc::strong_count(&self.private) > 1
    }

    pub(super) fn profile(&mut self, command: Command) -> Result<Step> {
        let mut settings = Settings::load(&self.home);
        let mut response = json!({});
        match command {
            Command::Dictation {} => response = self.dictation(),
            Command::SetDefaults {
                fillers_off,
                self_correction,
            } => {
                settings.defaults.fillers_off = fillers_off;
                settings.defaults.self_correction = self_correction;
                settings.save(&self.home)?;
            }
            Command::SetLanguages { languages } => {
                settings.languages = Languages::chosen(&languages).ok_or("language")?.stored();
                settings.save(&self.home)?;
            }
            Command::SetIncognito { on } => {
                if self.dictating() {
                    return Err("busy");
                }
                settings.incognito = on;
                settings.save(&self.home)?;
                lock(&self.private).take();
            }
            Command::SelectProfile { id } => {
                if let Some(id) = &id {
                    let known = changes(&self.home)?;
                    if !known.iter().any(|c| c.id == *id && c.profile.is_some()) {
                        return Err("profile");
                    }
                }
                settings.active = id;
                settings.save(&self.home)?;
            }
            Command::SaveProfile {
                id,
                name,
                fillers_off,
                formatting,
                self_correction,
                vocabulary,
            } => {
                let mut terms: Vec<String> = Vec::new();
                for term in vocabulary
                    .iter()
                    .map(|t| t.trim())
                    .filter(|t| !t.is_empty())
                {
                    if !valid_term(term) || terms.len() >= MAX_TERMS {
                        return Err("word");
                    }
                    if !terms.iter().any(|t| t == term) {
                        terms.push(term.into());
                    }
                }
                let voice = Voice {
                    fillers_off,
                    formatting,
                    self_correction,
                    vocabulary_set: terms,
                };
                response = json!({"id": self.save_profile(id, &name, voice)?});
            }
            Command::RemoveProfile { id } => {
                let known = changes(&self.home)?;
                if !known.iter().any(|c| c.id == id && c.profile.is_some()) {
                    return Err("profile");
                }
                change_profile(&self.home, id, None)?;
            }
            Command::Learn {
                id,
                baseline,
                current,
            } => self.learn(&id, &baseline, &current)?,
            Command::UndoLearning { id } => self.lessons.undo(&id, self.glossary.path())?,
            Command::Discard { id } => self.discard(&id)?,
        }
        Ok(Step::Done(response))
    }

    fn discard(&mut self, id: &str) -> Result<()> {
        if self.dictating() {
            return Err("busy");
        }
        if lock(&self.private).take_if(|c| c.id == id).is_some() {
            return Ok(());
        }
        let clip = self
            .recordings
            .pending()
            .into_iter()
            .find(|p| p.id == id && p.text.is_none())
            .ok_or("session")?;
        let recording = self.recordings.open(&clip).map_err(|_| "storage")?;
        fs::remove_file(&recording.wav).map_err(|_| "storage")?;
        let _ = fs::remove_file(recording.quarantine_path());
        Voice::thaw(self.recordings.dir(), id);
        Ok(())
    }
}

/// `vaults.profiles.cases`, which Swift reads in `VaultContractTests`: any order leaves the same profile.
#[test]
fn shared_profile_contract() {
    let v: Value =
        serde_json::from_str(include_str!("../../../contract/tsb1-vectors.json")).unwrap();
    let cases = v["vaults"]["profiles"]["cases"].as_array().unwrap();
    assert!(!cases.is_empty());
    for case in cases {
        let texts: Vec<&str> = case["changes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c.as_str().unwrap())
            .collect();
        let expected: Vec<Value> = case["winner"]
            .as_u64()
            // Compared as this device reads it: optional settings take their default.
            .map(|i| Change::parse(texts[i as usize].as_bytes()).unwrap())
            .map(|c| serde_json::to_value(c).unwrap())
            .into_iter()
            .collect();
        let backwards: Vec<&str> = texts.iter().rev().copied().collect();
        for order in [&texts, &backwards] {
            let home = tempfile::tempdir().unwrap();
            fs::create_dir(home.path().join("data")).unwrap();
            for change in order {
                receive(home.path(), change.as_bytes()).unwrap();
            }
            let stored: Vec<Value> = changes(home.path())
                .unwrap()
                .iter()
                .map(|c| serde_json::to_value(c).unwrap())
                .collect();
            assert_eq!(stored, expected, "{}", case["name"]);
        }
    }
}
