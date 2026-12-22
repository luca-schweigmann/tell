//! Profiles, incognito, learning and self-correction, driven only through the
//! JSON commands Kotlin sends. Synthetic speech, real files.
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tell_android_ffi::runtime::Runtime;
use tell_core::asr::{AsrEngine, AsrError};
use tempfile::{tempdir, TempDir};

type Reply = Result<Value, &'static str>;

/// Runs commands from the app in the middle of its own recognition.
struct Speech {
    phone: Arc<Runtime<Speech>>,
    home: PathBuf,
    says: Result<String, ()>,
    during: Mutex<Vec<Value>>,
}

impl AsrEngine for Speech {
    fn name(&self) -> String {
        "synthetic".into()
    }
    fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
        for command in self.during.lock().unwrap().drain(..) {
            call(&self.phone, &self.home, command).unwrap();
        }
        self.says
            .clone()
            .map_err(|()| AsrError::Decode("synthetic".into()))
    }
}

fn call(runtime: &Runtime<Speech>, home: &Path, args: Value) -> Reply {
    let request = serde_json::from_value(args).unwrap();
    runtime.request(home, request, |model, _| {
        Ok(model.as_ref().ok_or("model")?)
    })
}

struct Phone {
    dir: TempDir,
    runtime: Arc<Runtime<Speech>>,
}

impl Phone {
    fn new() -> Self {
        let phone = Self {
            dir: tempdir().unwrap(),
            runtime: Arc::new(Runtime::new()),
        };
        phone.state(); // creates the empty lock file
        phone
    }

    fn restart(&mut self) {
        self.runtime = Arc::new(Runtime::new());
        self.state();
    }

    fn home(&self) -> &Path {
        self.dir.path()
    }

    fn call(&self, args: Value) -> Reply {
        call(&self.runtime, self.home(), args)
    }

    fn ok(&self, args: Value) -> Value {
        let shown = args.to_string();
        self.call(args).unwrap_or_else(|e| panic!("{shown}: {e}"))
    }

    fn state(&self) -> Value {
        self.ok(json!({"op": "dictation"}))
    }

    fn library(&self) -> Value {
        self.ok(json!({"op": "library"}))
    }

    fn begin(&self) -> String {
        let id = self.ok(json!({"op": "begin"}))["id"].clone();
        let id = id.as_str().unwrap().to_owned();
        self.runtime.append(&id, &[2500; 16_000]).unwrap();
        id
    }

    fn seal(&self, id: &str) {
        self.ok(json!({"op": "seal", "id": id, "interrupted": false}));
    }

    fn record(&self) -> String {
        let id = self.begin();
        self.seal(&id);
        id
    }

    fn decode_during(&self, id: &str, says: Result<&str, ()>, during: Vec<Value>) -> Reply {
        let mut speech = Some(Speech {
            phone: self.runtime.clone(),
            home: self.home().into(),
            says: says.map(Into::into),
            during: Mutex::new(during),
        });
        let request = json!({"op": "decode", "id": id, "clean": true});
        let request = serde_json::from_value(request).unwrap();
        let reply = self.runtime.request(self.home(), request, |model, _| {
            Ok(model.insert(speech.take().unwrap()))
        });
        self.runtime.unload();
        reply
    }

    fn dictate(&self, says: &str) -> (String, String) {
        let id = self.record();
        let reply = self.decode_during(&id, Ok(says), vec![]).unwrap();
        (id, reply["text"].as_str().unwrap().into())
    }

    fn glossary(&self) -> Option<Vec<u8>> {
        fs::read(self.home().join("data/glossary.json")).ok()
    }

    /// Every file with its size and a hash of its bytes.
    fn disk(&self) -> BTreeMap<PathBuf, (usize, u64)> {
        fn walk(dir: &Path, all: &mut BTreeMap<PathBuf, (usize, u64)>) {
            for entry in fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    walk(&path, all);
                } else {
                    let bytes = fs::read(&path).unwrap();
                    let mut hash = DefaultHasher::new();
                    bytes.hash(&mut hash);
                    all.insert(path, (bytes.len(), hash.finish()));
                }
            }
        }
        let mut all = BTreeMap::new();
        walk(self.home(), &mut all);
        all
    }
}

struct Rng(u64);

impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
    fn flag(&mut self) -> bool {
        self.below(2) == 1
    }
}

const RAW: &str = "Ähm, Treffen um 14 Uhr, äh nein, um 15 Uhr mit mauriz.";

#[derive(Clone, Copy, PartialEq, Debug)]
struct Style {
    fillers_off: bool,
    formatting: bool,
    self_correction: bool,
    own_words: bool,
}

const DEFAULT: Style = Style {
    fillers_off: true,
    formatting: true,
    self_correction: true,
    own_words: false,
};

impl Style {
    fn random(rng: &mut Rng) -> Self {
        Self {
            fillers_off: rng.flag(),
            formatting: rng.flag(),
            self_correction: rng.flag(),
            own_words: rng.flag(),
        }
    }

    fn save(self, id: Option<&str>, name: &str) -> Value {
        let words = if self.own_words {
            vec!["Zebra"]
        } else {
            vec![]
        };
        json!({
            "op": "saveProfile", "id": id, "name": name, "fillersOff": self.fillers_off,
            "formatting": self.formatting, "selfCorrection": self.self_correction,
            "vocabulary": words,
        })
    }

    /// What RAW must become, written down by hand.
    fn text(self) -> String {
        let name = if self.formatting && !self.own_words {
            "Mauritz"
        } else {
            "mauriz"
        };
        let body = match (self.formatting && self.self_correction, self.fillers_off) {
            (true, true) => "Treffen um 15 Uhr",
            (true, false) => "Ähm, Treffen um 15 Uhr",
            (false, true) => "Treffen um 14 Uhr, nein, um 15 Uhr",
            (false, false) => "Ähm, Treffen um 14 Uhr, äh nein, um 15 Uhr",
        };
        format!("{body} mit {name}.")
    }
}

/// The profiles as the user last left them.
#[derive(Default)]
struct Profiles {
    all: BTreeMap<String, Style>,
    active: Option<String>,
}

impl Profiles {
    fn style(&self) -> Style {
        let active = self.active.as_ref();
        active.map_or(DEFAULT, |id| self.all[id])
    }

    fn random_change(&mut self, rng: &mut Rng, phone: &Phone) -> Value {
        let ids: Vec<_> = self.all.keys().cloned().collect();
        let style = Style::random(rng);
        match rng.below(5) {
            0 | 1 if !ids.is_empty() => {
                let id = ids[rng.below(ids.len())].clone();
                self.active = Some(id.clone());
                json!({"op": "selectProfile", "id": id})
            }
            2 if self.active.is_some() => {
                let id = self.active.clone().unwrap();
                self.all.insert(id.clone(), style);
                style.save(Some(&id), "Geändert")
            }
            3 if self.active.is_some() => {
                let id = self.active.take().unwrap();
                self.all.remove(&id);
                json!({"op": "removeProfile", "id": id})
            }
            4 => {
                self.active = None;
                json!({"op": "selectProfile", "id": null})
            }
            _ => {
                let id = phone.ok(style.save(None, "Neu"))["id"].clone();
                let id = id.as_str().unwrap().to_owned();
                self.all.insert(id.clone(), style);
                self.active = Some(id.clone());
                json!({"op": "selectProfile", "id": id})
            }
        }
    }
}

#[test]
fn a_dictation_keeps_the_profile_it_started_with() {
    let mut late_changes = 0;
    for seed in 1..=40 {
        let mut rng = Rng(seed * 7919);
        let mut phone = Phone::new();
        phone.ok(json!({"op": "addWord", "word": "Mauritz"}));
        fs::write(
            phone.home().join("data/glossary.json"),
            br#"{"terms":["Mauritz"],"aliases":{"mauriz":"Mauritz"}}"#,
        )
        .unwrap();
        let mut model = Profiles::default();
        for _ in 0..4 {
            for _ in 0..rng.below(3) {
                let change = model.random_change(&mut rng, &phone);
                phone.ok(change);
            }
            let started_with = model.style();
            let id = phone.begin();
            for _ in 0..rng.below(3) {
                let change = model.random_change(&mut rng, &phone);
                phone.ok(change);
            }
            if rng.below(4) == 0 {
                phone.restart(); // the process died while recording
            } else {
                phone.seal(&id);
            }
            let change = model.random_change(&mut rng, &phone);
            phone.ok(change);
            if rng.flag() {
                phone.restart();
            }
            if rng.below(3) == 0 {
                assert_eq!(phone.decode_during(&id, Err(()), vec![]), Err("asr"));
            }
            let during = vec![model.random_change(&mut rng, &phone)];
            let reply = phone.decode_during(&id, Ok(RAW), during).unwrap();
            assert_eq!(reply["text"], started_with.text(), "seed {seed}");
            assert_eq!(reply.get("private"), None);
            late_changes += usize::from(model.style().text() != started_with.text());

            let shown = phone.state();
            assert_eq!(shown["active"], json!(model.active));
            assert_eq!(shown["profiles"].as_array().unwrap().len(), model.all.len());
        }
        let left = fs::read_dir(phone.home().join("recordings")).unwrap();
        let left = left.map(|e| e.unwrap().file_name().into_string().unwrap());
        assert_eq!(left.filter(|n| n.ends_with(".profile.json")).count(), 0);
    }
    assert!(late_changes > 40, "only {late_changes} meaningful changes");
}

#[test]
fn profiles_are_stored_as_tellsync_reads_them() {
    let phone = Phone::new();
    let id = phone.ok(DEFAULT.save(None, " Mail "))["id"].clone();
    let file = phone.home().join("data/profiles.json");
    let read = || serde_json::from_slice::<Value>(&fs::read(&file).unwrap()).unwrap();
    let created = read()[0].clone();
    assert_eq!(created["id"], id);
    assert_eq!(id, json!(id.as_str().unwrap().to_uppercase()));
    assert_eq!(created["revision"], 1);
    // Every key `DictationProfile` decodes without a default, plus ours.
    assert_eq!(
        created["profile"],
        json!({
            "id": id, "name": "Mail", "sttEngine": "standard", "language": "auto",
            "vocabularySet": [], "fillersOff": true, "formatting": true, "bundleIDs": [],
            "domains": [], "delivery": "pasteAndCopy", "selfCorrection": true,
        })
    );

    // A profile from another device: its own fields survive an edit, ours has a default.
    let mut foreign = read();
    foreign[0]["profile"]["bundleIDs"] = json!(["com.example.mail"]);
    foreign[0]["profile"]["hotkey"] = json!("cmd+1");
    let fields = foreign[0]["profile"].as_object_mut().unwrap();
    fields.remove("selfCorrection");
    fs::write(&file, foreign.to_string()).unwrap();
    assert_eq!(phone.state()["profiles"][0]["selfCorrection"], true);
    phone.ok(DEFAULT.save(id.as_str(), "Post"));
    let edited = read()[0].clone();
    assert_eq!(edited["revision"], 2);
    assert_ne!(edited["operation"], created["operation"]);
    assert_eq!(edited["profile"]["bundleIDs"], json!(["com.example.mail"]));
    assert_eq!(edited["profile"]["hotkey"], "cmd+1");

    phone.ok(json!({"op": "selectProfile", "id": id}));
    phone.ok(json!({"op": "removeProfile", "id": id}));
    assert_eq!(read()[0]["revision"], 3);
    assert_eq!(read()[0].get("profile"), None);
    assert_eq!(phone.state()["active"], Value::Null);
    for gone in [
        json!({"op": "selectProfile", "id": id}),
        json!({"op": "removeProfile", "id": id}),
        DEFAULT.save(id.as_str(), "Zurück"),
        DEFAULT.save(None, "  "),
    ] {
        assert_eq!(phone.call(gone), Err("profile"));
    }

    // Damaged profiles never cost a dictation and are never overwritten.
    fs::write(&file, "kaputt").unwrap();
    assert_eq!(phone.call(DEFAULT.save(None, "Neu")), Err("storage"));
    assert_eq!(fs::read(&file).unwrap(), b"kaputt");
    assert_eq!(phone.dictate("Hallo Welt.").1, "Hallo Welt.");
}

#[test]
fn incognito_leaves_nothing_behind() {
    for seed in 1..=25 {
        let mut rng = Rng(seed * 104_729);
        let mut phone = Phone::new();
        let (old, _) = phone.dictate("Wir nutzen super base.");
        let waiting = phone.record();
        phone.ok(json!({"op": "setIncognito", "on": true}));
        let before = phone.disk();
        let mut open: Option<String> = None;
        for _ in 0..12 {
            match rng.below(7) {
                0 | 1 => {
                    let id = phone.begin();
                    assert!(id.starts_with("private-"));
                    let toggle = json!({"op": "setIncognito", "on": false});
                    assert_eq!(phone.call(toggle), Err("busy"));
                    assert_eq!(phone.disk(), before, "seed {seed}: while recording");
                    phone.seal(&id);
                    open = Some(id);
                }
                2 => {
                    if let Some(id) = &open {
                        assert_eq!(phone.decode_during(id, Err(()), vec![]), Err("asr"));
                        assert_eq!(phone.library()["pending"][0]["id"], json!(id));
                    }
                }
                3 => {
                    if let Some(id) = open.take() {
                        let reply = phone.decode_during(&id, Ok(RAW), vec![]).unwrap();
                        assert_eq!(reply["private"], true);
                        assert_eq!(phone.decode_during(&id, Ok(RAW), vec![]), Err("private"));
                    }
                }
                4 => {
                    if let Some(id) = open.take() {
                        phone.ok(json!({"op": "discard", "id": id}));
                    }
                }
                5 => {
                    let refused = [
                        json!({"op": "learn", "id": old, "baseline": "Wir nutzen super base.",
                               "current": "Wir nutzen Supabase."}),
                        json!({"op": "correct", "id": old, "offset": 11, "original": "super",
                               "replacement": "Super"}),
                    ];
                    for command in refused {
                        assert_eq!(phone.call(command), Err("private"));
                    }
                    let reply = phone.decode_during(&waiting, Ok("Spät."), vec![]);
                    assert_eq!(reply, Err("private"));
                }
                _ => {
                    phone.restart();
                    open = None; // memory only
                }
            }
            assert_eq!(phone.disk(), before, "seed {seed}");
            assert_eq!(phone.state()["incognito"], true);
        }
        // Switching it off forgets the private audio and frees the older recording.
        phone.ok(json!({"op": "setIncognito", "on": false}));
        assert_eq!(phone.library()["pending"].as_array().unwrap().len(), 1);
        assert!(phone.decode_during(&waiting, Ok("Spät."), vec![]).is_ok());
    }
}

#[test]
fn unreadable_settings_count_as_incognito() {
    for damaged in ["", "{", "[]", "{}", r#"{"incognito":null}"#] {
        let phone = Phone::new();
        fs::write(phone.home().join("data/dictation.json"), damaged).unwrap();
        assert!(tell_android_ffi::profiles::incognito(phone.home()));
        let before = phone.disk();
        let id = phone.record();
        let reply = phone.decode_during(&id, Ok("Hallo Welt."), vec![]);
        let expected = json!({"id": id, "text": "Hallo Welt.", "private": true});
        assert_eq!(reply, Ok(expected));
        assert_eq!(phone.disk(), before);
    }
    assert!(!tell_android_ffi::profiles::incognito(Phone::new().home()));
}

/// (spoken, corrected by the user, the word it teaches)
const LESSONS: [(&str, &str, &str); 4] = [
    ("Wir nutzen super base.", "Wir nutzen Supabase.", "Supabase"),
    ("Wir nutzen git hub.", "Wir nutzen GitHub.", "GitHub"),
    ("Frag bitte moritz.", "Frag bitte Mauritz.", "Mauritz"),
    ("Wir nutzen supa bass.", "Wir nutzen Supabase.", "Supabase"),
];

fn learn(phone: &Phone, id: &str, text: &str, corrected: &str) {
    let field = |middle: &str| format!("Hallo,\n{middle}\nGruß");
    phone.ok(json!({
        "op": "learn", "id": id, "baseline": field(text), "current": field(corrected),
    }));
}

#[test]
fn undo_restores_the_dictionary_and_spares_everything_newer() {
    let (mut exact, mut stale) = (0, 0);
    for seed in 1..=60 {
        let mut rng = Rng(seed * 15_485_863);
        let phone = Phone::new();
        let spoken = LESSONS.map(|(says, ..)| {
            let id = phone.record();
            phone.decode_during(&id, Ok(says), vec![]).unwrap();
            id
        });
        if rng.flag() {
            // Written by another device: unusual order, unknown fields, own formatting.
            let foreign = r#"{ "zukunft": [1], "terms": ["Zoe", "Anna"] }"#;
            fs::write(phone.home().join("data/glossary.json"), foreign).unwrap();
        }
        // Receipts with the dictionary before them. A change by hand makes them all stale.
        let mut receipts: Vec<(String, Option<Vec<u8>>, bool)> = Vec::new();
        let mut by_hand: BTreeMap<String, bool> = BTreeMap::new();
        for step in 0..14 {
            match rng.below(6) {
                0..=2 => {
                    let n = rng.below(LESSONS.len());
                    let before = phone.glossary();
                    let (says, corrected, word) = LESSONS[n];
                    learn(&phone, &spoken[n], says, corrected);
                    let learned = phone.state()["learned"].clone();
                    assert_eq!(learned["words"], json!([word]));
                    let id = learned["id"].as_str().unwrap().to_owned();
                    assert!(receipts.iter().all(|r| r.0 != id));
                    receipts.push((id, before, true));
                    by_hand.retain(|w, kept| w != word || *kept);
                }
                3 => {
                    let word = match rng.below(3) {
                        0 => LESSONS[rng.below(LESSONS.len())].2.to_owned(),
                        _ => format!("Wort{step}"),
                    };
                    let _ = phone.call(json!({"op": "addWord", "word": word}));
                    by_hand.insert(word, true);
                    receipts.iter_mut().for_each(|r| r.2 = false);
                }
                4 => {
                    let words = phone.library()["words"].clone();
                    if let Some(word) = words.as_array().unwrap().last() {
                        phone.ok(json!({"op": "removeWord", "word": word}));
                        by_hand.insert(word.as_str().unwrap().into(), false);
                        receipts.iter_mut().for_each(|r| r.2 = false);
                    }
                }
                _ if !receipts.is_empty() => {
                    let last = receipts.len() - 1;
                    let n = if rng.flag() {
                        last
                    } else {
                        rng.below(last + 1)
                    };
                    let (id, before, clean) = receipts.remove(n);
                    let undo = json!({"op": "undoLearning", "id": id});
                    phone.ok(undo.clone());
                    if clean && n == last {
                        assert_eq!(phone.glossary(), before, "seed {seed}, step {step}");
                        exact += 1;
                    } else {
                        stale += 1;
                        // Everything around it now differs from what it remembers.
                        receipts.iter_mut().for_each(|r| r.2 = false);
                    }
                    let now = phone.glossary();
                    assert_eq!(phone.call(undo), Err("undo"));
                    assert_eq!(phone.glossary(), now);
                }
                _ => {}
            }
            let words = phone.library()["words"].clone();
            let words = words.as_array().unwrap();
            for (word, present) in &by_hand {
                assert_eq!(
                    words.contains(&json!(word)),
                    *present,
                    "seed {seed}, step {step}: {word}"
                );
            }
            let aliases = phone.library()["aliases"].clone();
            for target in aliases.as_object().unwrap().values() {
                assert!(words.contains(target), "seed {seed}: alias to nothing");
            }
        }
        assert!(!phone.home().join("data/corrections.jsonl").exists());
    }
    assert!(exact > 30 && stale > 30, "{exact} exact, {stale} stale");
}

#[test]
fn undo_keeps_what_something_newer_also_stands_for() {
    let phone = Phone::new();
    let (says, corrected, word) = LESSONS[0];
    let (id, text) = phone.dictate(says);
    let lesson = || {
        learn(&phone, &id, &text, corrected);
        phone.state()["learned"]["id"].clone()
    };
    let undo = |id: &Value| phone.ok(json!({"op": "undoLearning", "id": id}));

    // The user adds the learned word by hand. It is already there, but now it is theirs.
    let first = lesson();
    let add = json!({"op": "addWord", "word": word});
    assert_eq!(phone.call(add), Err("word"));
    undo(&first);
    assert_eq!(phone.library()["words"], json!([word]));

    // Two lessons for one word: the older undo leaves the word to the newer one.
    phone.ok(json!({"op": "removeWord", "word": word}));
    let (first, second) = (lesson(), lesson());
    undo(&first);
    assert_eq!(phone.library()["words"], json!([word]));
    undo(&second);
}

#[test]
fn a_correction_in_the_history_can_be_undone_too() {
    let phone = Phone::new();
    let (id, _) = phone.dictate("Im park.");
    let tap = json!({"op": "correct", "id": id, "offset": 3, "original": "park",
                     "replacement": "Garten"});
    phone.ok(tap);
    assert_eq!(phone.library()["aliases"], json!({"park": "Garten"}));
    let learned = phone.state()["learned"].clone();
    assert_eq!(learned["words"], json!(["Garten"]));
    phone.ok(json!({"op": "undoLearning", "id": learned["id"]}));
    assert_eq!(phone.glossary(), None);
    // The text keeps what the user typed.
    assert_eq!(phone.library()["entries"][0]["text"], "Im Garten.");
}

#[test]
fn rewriting_or_changing_facts_teaches_nothing() {
    let phone = Phone::new();
    let (id, text) = phone.dictate("Wir treffen uns um 14 Uhr im Büro.");
    for current in [
        text.as_str(),
        "",
        "Ganz andere Worte ohne jeden Bezug zum gesprochenen Text davor.",
        "Wir treffen uns um 15 Uhr im Büro.",
    ] {
        phone.ok(json!({"op": "learn", "id": id, "baseline": text, "current": current}));
        assert_eq!(phone.glossary(), None, "{current}");
    }
    assert_eq!(phone.state()["learned"], Value::Null);
}

#[test]
fn a_correction_next_to_a_full_stop_is_only_that_word() {
    for (fixed, learned) in [("Kaffe", "Kaffe"), ("KaffeeX", "KaffeeX")] {
        let phone = Phone::new();
        let (id, text) = phone.dictate("Bis morgen. Ich bringe Kaffee mit.");
        let current = text.replace("Kaffee", fixed);
        phone.ok(json!({"op": "learn", "id": id, "baseline": text, "current": current}));
        assert_eq!(phone.state()["learned"]["words"], json!([learned]));
    }
}

#[test]
fn self_correction_is_on_and_can_be_switched_off() {
    let phone = Phone::new();
    let says = "Treffen um 14 Uhr, äh nein, um 15 Uhr.";
    assert_eq!(phone.dictate(says).1, "Treffen um 15 Uhr.");
    for (fillers_off, self_correction, expected) in [
        (true, false, "Treffen um 14 Uhr, nein, um 15 Uhr."),
        (false, false, says),
        (false, true, "Treffen um 15 Uhr."),
        (true, true, "Treffen um 15 Uhr."),
    ] {
        phone.ok(json!({"op": "setDefaults", "fillersOff": fillers_off,
                        "selfCorrection": self_correction}));
        assert_eq!(phone.dictate(says).1, expected);
    }
    // A profile decides for itself.
    let style = Style {
        self_correction: false,
        ..DEFAULT
    };
    let id = phone.ok(style.save(None, "Wörtlich"))["id"].clone();
    phone.ok(json!({"op": "selectProfile", "id": id}));
    assert_eq!(phone.dictate(says).1, "Treffen um 14 Uhr, nein, um 15 Uhr.");
}

#[test]
fn only_audio_without_text_can_be_discarded() {
    let phone = Phone::new();
    let (done, _) = phone.dictate("Hallo Welt.");
    let before = phone.disk();
    for id in [done.as_str(), "rec-unbekannt", "../data/glossary"] {
        let reply = phone.call(json!({"op": "discard", "id": id}));
        assert_eq!(reply, Err("session"));
    }
    let id = phone.begin();
    assert_eq!(phone.call(json!({"op": "discard", "id": id})), Err("busy"));
    phone.seal(&id);
    phone.ok(json!({"op": "discard", "id": id}));
    assert_eq!(phone.disk(), before);
}
