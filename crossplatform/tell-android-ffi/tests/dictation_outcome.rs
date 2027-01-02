//! What happens to a dictation that was not understood, and how it comes back.
//! Driven only through the JSON commands Kotlin sends. Synthetic speech, real files.
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
    sync::Mutex,
};
use tell_android_ffi::Tell;
use tell_core::asr::{AsrEngine, AsrError};
use tempfile::{tempdir, TempDir};

type Reply = Result<Value, &'static str>;

/// The answers of the recognizer in order. After the last one it hears nothing more.
struct Says(Mutex<Vec<Result<String, ()>>>);

impl AsrEngine for Says {
    fn name(&self) -> String {
        "synthetic".into()
    }
    fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
        let mut answers = self.0.lock().unwrap();
        let next = match answers.is_empty() {
            true => Ok(String::new()),
            false => answers.remove(0),
        };
        next.map_err(|()| AsrError::Decode("synthetic".into()))
    }
}

struct Phone {
    dir: TempDir,
    tell: Tell,
}

impl Phone {
    fn new() -> Self {
        let dir = tempdir().unwrap();
        let tell = Tell::open(dir.path()).unwrap();
        Self { dir, tell }
    }

    fn restart(&mut self) {
        self.tell = Tell::open(self.dir.path()).unwrap();
    }

    fn call(&mut self, args: Value) -> Reply {
        let request = serde_json::from_value(args).unwrap();
        self.tell.request(request, |_| panic!("unexpected ASR"))
    }

    fn ok(&mut self, args: Value) -> Value {
        let shown = args.to_string();
        self.call(args).unwrap_or_else(|e| panic!("{shown}: {e}"))
    }

    fn languages(&mut self, languages: &str) {
        self.ok(json!({"op": "setLanguages", "languages": languages}));
    }

    /// Three seconds, a pause, three seconds.
    fn record(&mut self) -> String {
        let id = self.ok(json!({"op": "begin"}))["id"].clone();
        let id = id.as_str().unwrap().to_owned();
        for (level, seconds) in [(2500, 3.0), (0, 0.6), (2500, 3.0)] {
            let samples = vec![level; (seconds * 16_000.0) as usize];
            self.tell.append(&id, &samples).unwrap();
        }
        self.ok(json!({"op": "seal", "id": id, "interrupted": false}));
        id
    }

    fn decode(&mut self, id: &str, answers: &[Result<&str, ()>]) -> Reply {
        let answers = answers.iter().map(|a| a.map(Into::into)).collect();
        let engine = Says(Mutex::new(answers));
        let request = json!({"op": "decode", "id": id, "clean": true});
        let request = serde_json::from_value(request).unwrap();
        self.tell.request(request, |_| Ok(&engine))
    }

    fn library(&mut self) -> Value {
        self.ok(json!({"op": "library"}))
    }

    fn ids(&mut self, list: &str) -> BTreeSet<String> {
        let library = self.library();
        let ids = library[list].as_array().unwrap().iter();
        let all: Vec<_> = ids.map(|e| e["id"].as_str().unwrap().to_owned()).collect();
        let set: BTreeSet<_> = all.iter().cloned().collect();
        assert_eq!(set.len(), all.len(), "duplicates in {list}");
        set
    }

    fn disk(&self) -> BTreeMap<String, Vec<u8>> {
        fn walk(dir: &Path, all: &mut BTreeMap<String, Vec<u8>>) {
            for entry in fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    walk(&path, all);
                } else {
                    all.insert(path.display().to_string(), fs::read(&path).unwrap());
                }
            }
        }
        let mut all = BTreeMap::new();
        walk(self.dir.path(), &mut all);
        all
    }
}

#[test]
fn the_choice_is_stored_survives_a_restart_and_rejects_nonsense() {
    let mut phone = Phone::new();
    let state = phone.ok(json!({"op": "dictation"}));
    assert_eq!(state["languages"], "auto");
    let options = state["languageOptions"].as_array().unwrap().clone();
    assert_eq!(
        (options.len(), &options[0], &options[1]),
        (25, &json!("de"), &json!("en"))
    );
    for code in &options {
        phone.languages(code.as_str().unwrap());
    }
    phone.languages(" en ,de,EN");
    phone.restart();
    assert_eq!(phone.ok(json!({"op": "dictation"}))["languages"], "en,de");
    for bad in ["", "xx", "de,xx", "auto,de", "de,,en"] {
        let reply = phone.call(json!({"op": "setLanguages", "languages": bad}));
        assert_eq!(reply, Err("language"), "{bad:?}");
    }
    // The other switches leave the choice alone, and it leaves them alone.
    phone.ok(json!({"op": "setDefaults", "fillersOff": false, "selfCorrection": false}));
    phone.languages("de");
    let state = phone.ok(json!({"op": "dictation"}));
    assert_eq!(state["languages"], "de");
    assert_eq!(
        (&state["fillersOff"], &state["incognito"]),
        (&json!(false), &json!(false))
    );
}

#[test]
fn settings_of_an_older_version_stay_valid_and_automatic() {
    let mut phone = Phone::new();
    let old = r#"{"incognito":false,"active":null,"defaults":{"fillersOff":false}}"#;
    fs::write(phone.dir.path().join("data/dictation.json"), old).unwrap();
    let state = phone.ok(json!({"op": "dictation"}));
    assert_eq!(
        (&state["languages"], &state["incognito"]),
        (&json!("auto"), &json!(false))
    );
    assert_eq!(state["fillersOff"], false);
    let id = phone.record();
    assert_eq!(
        phone.decode(&id, &[Ok("Привет 先生")]).unwrap()["text"],
        "Привет 先生"
    );
}

#[test]
fn a_foreign_script_inserts_nothing_and_a_corrected_choice_brings_the_dictation_back() {
    let mut phone = Phone::new();
    phone.languages("de,en");
    let id = phone.record();
    let before = phone.disk();
    for _ in 0..2 {
        assert_eq!(
            phone.decode(&id, &[Ok("Привет, как дела?")]),
            Err("notUnderstood")
        );
        assert_eq!(
            phone.disk(),
            before,
            "no text, no raw text, untouched audio"
        );
        assert_eq!(phone.ids("pending"), [id.clone()].into());
        phone.restart();
    }
    phone.languages("de,ru");
    let reply = phone.decode(&id, &[Ok("Привет, как дела?")]).unwrap();
    assert_eq!(reply["text"], "Привет, как дела?");
    assert_eq!(
        phone.decode(&id, &[Ok("Привет")]),
        Err("session"),
        "no second copy"
    );
    assert_eq!(phone.ids("entries"), [id].into());
    assert!(phone.ids("pending").is_empty());
}

#[test]
fn a_foreign_script_anywhere_in_a_long_dictation_saves_no_part_of_it() {
    struct Segments(Says);
    impl AsrEngine for Segments {
        fn name(&self) -> String {
            self.0.name()
        }
        fn transcribe(&self, samples: &[f32], rate: u32) -> Result<String, AsrError> {
            self.0.transcribe(samples, rate)
        }
        fn max_segment_seconds(&self) -> Option<f32> {
            Some(3.0)
        }
    }
    let mut phone = Phone::new();
    phone.languages("de");
    let id = phone.record();
    let before = phone.disk();
    let answers = vec![Ok("Der erste Teil war gut.".into()), Ok("先生".into())];
    let engine = Segments(Says(Mutex::new(answers)));
    let request = serde_json::from_value(json!({"op": "decode", "id": id, "clean": true}));
    let reply = phone.tell.request(request.unwrap(), |_| Ok(&engine));
    assert_eq!(reply, Err("notUnderstood"));
    assert_eq!(phone.disk(), before);
}

#[test]
fn incognito_forgets_what_was_not_understood_but_keeps_a_failure_for_a_retry() {
    let mut phone = Phone::new();
    phone.languages("de");
    phone.ok(json!({"op": "setIncognito", "on": true}));
    let before = phone.disk();
    let id = phone.record();
    assert_eq!(phone.decode(&id, &[Err(())]), Err("asr"));
    assert_eq!(phone.ids("pending"), [id.clone()].into(), "still in memory");
    assert_eq!(phone.decode(&id, &[Ok("先生")]), Err("notUnderstood"));
    assert!(phone.ids("pending").is_empty(), "gone from memory");
    assert_eq!(phone.decode(&id, &[Ok("Hallo.")]), Err("private"));
    assert_eq!(phone.disk(), before, "never on disk");
    let next = phone.record();
    let reply = phone.decode(&next, &[Ok("Hallo.")]).unwrap();
    assert_eq!(
        (&reply["text"], &reply["private"]),
        (&json!("Hallo."), &json!(true))
    );
}

#[test]
fn too_little_text_gets_a_second_run_that_can_never_cost_the_first() {
    let whole = "Ich komme morgen.";
    let both = "Ich komme morgen. Bitte schick mir die Datei.";
    let second = "Bitte schick mir die Datei.";
    for incognito in [false, true] {
        for (answers, text) in [
            (vec![Ok(whole), Ok(whole), Ok(second)], both),
            (vec![Ok(whole), Ok(whole), Err(())], whole),
            (vec![Ok(whole), Err(())], whole),
            (vec![Ok(whole), Ok(whole), Ok("先生先生先生")], whole),
        ] {
            let mut phone = Phone::new();
            phone.languages("de,en");
            phone.ok(json!({"op": "setIncognito", "on": incognito}));
            let id = phone.record();
            assert_eq!(
                phone.decode(&id, &answers).unwrap()["text"],
                text,
                "{answers:?}"
            );
        }
    }
}

#[test]
fn a_synced_profile_adds_its_language_but_never_locks_one_out() {
    let mut phone = Phone::new();
    let id = phone.ok(json!({
        "op": "saveProfile", "id": null, "name": "Russisch", "fillersOff": true,
        "formatting": true, "selfCorrection": true, "vocabulary": [],
    }))["id"]
        .clone();
    let file = phone.dir.path().join("data/profiles.json");
    let mut stored: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
    stored[0]["profile"]["language"] = json!("ru-RU");
    fs::write(&file, stored.to_string()).unwrap();
    phone.languages("de");
    let recorded = phone.record();
    assert_eq!(
        phone.decode(&recorded, &[Ok("Привет.")]),
        Err("notUnderstood")
    );
    phone.ok(json!({"op": "selectProfile", "id": id}));
    assert!(phone.decode(&recorded, &[Ok("Привет.")]).is_ok());
    let recorded = phone.record();
    assert!(phone.decode(&recorded, &[Ok("Hallo.")]).is_ok());
    // Automatic stays automatic.
    phone.languages("auto");
    let recorded = phone.record();
    assert!(phone.decode(&recorded, &[Ok("先生")]).is_ok());
}

struct Rng(u64);

impl Rng {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
}

/// (spoken, the choices that understand it)
const SPOKEN: [(&str, &[&str]); 4] = [
    ("Hallo Welt.", &["auto", "de", "de,en", "de,ru", "el"]),
    ("Привет.", &["auto", "de,ru"]),
    ("Καλημέρα.", &["auto", "el"]),
    ("先生.", &["auto"]),
];
const CHOICES: [&str; 5] = ["auto", "de", "de,en", "de,ru", "el"];

/// Any order of dictating, failing, retrying, switching and restarting. A
/// dictation is always exactly one of: waiting, a text, or discarded on purpose.
#[test]
fn no_dictation_is_lost_doubled_or_inserted_in_a_foreign_script() {
    let (mut refused, mut rescued, mut forgotten) = (0, 0, 0);
    for seed in 1..=60 {
        let mut rng = Rng(seed * 6_700_417);
        let mut phone = Phone::new();
        let (mut choice, mut incognito) = ("auto", false);
        let mut waiting: BTreeSet<String> = BTreeSet::new();
        let mut failed_before: BTreeSet<String> = BTreeSet::new();
        let mut texts: BTreeMap<String, String> = BTreeMap::new();
        let mut private: Option<String> = None;
        for step in 0..30 {
            let trace = format!("seed {seed}, step {step}, {choice}, incognito {incognito}");
            match rng.below(8) {
                0 | 1 => {
                    let id = phone.record();
                    assert_eq!(id.starts_with("private-"), incognito, "{trace}");
                    if incognito {
                        private = Some(id);
                    } else {
                        waiting.insert(id);
                    }
                }
                2 => {
                    choice = CHOICES[rng.below(CHOICES.len())];
                    phone.languages(choice);
                }
                3 if rng.below(2) == 0 => {
                    incognito = !incognito;
                    phone.ok(json!({"op": "setIncognito", "on": incognito}));
                    private = None;
                }
                4 if rng.below(2) == 0 => {
                    phone.restart();
                    private = None;
                }
                _ => {
                    let all: Vec<_> = waiting.iter().chain(&private).cloned().collect();
                    let Some(id) = all.get(rng.below(all.len().max(1))).cloned() else {
                        continue;
                    };
                    let (says, understood) = SPOKEN[rng.below(SPOKEN.len())];
                    let broken = rng.below(4) == 0;
                    let hidden = id.starts_with("private-");
                    let before = phone.disk();
                    let reply = phone.decode(&id, &[if broken { Err(()) } else { Ok(says) }]);
                    if incognito && !hidden {
                        assert_eq!(reply, Err("private"), "{trace}");
                    } else if broken {
                        assert_eq!(reply, Err("asr"), "{trace}");
                    } else if !understood.contains(&choice) {
                        assert_eq!(reply, Err("notUnderstood"), "{trace}: {says}");
                        refused += 1;
                        if hidden {
                            private = None;
                            forgotten += 1;
                        } else {
                            failed_before.insert(id.clone());
                        }
                    } else {
                        let text = reply.unwrap()["text"].as_str().unwrap().to_owned();
                        assert_eq!(text, says, "{trace}");
                        if hidden {
                            private = None;
                        } else {
                            rescued += usize::from(failed_before.remove(&id));
                            waiting.remove(&id);
                            texts.insert(id.clone(), text);
                        }
                    }
                    if hidden || waiting.contains(&id) {
                        assert_eq!(phone.disk(), before, "{trace}");
                    }
                }
            }
            let pending: BTreeSet<_> = waiting.iter().chain(&private).cloned().collect();
            assert_eq!(phone.ids("pending"), pending, "{trace}");
            let library = phone.library();
            let shown: BTreeMap<_, _> = library["entries"]
                .as_array()
                .unwrap()
                .iter()
                .map(|e| {
                    (
                        e["id"].as_str().unwrap().into(),
                        e["text"].as_str().unwrap().into(),
                    )
                })
                .collect();
            assert_eq!(shown, texts, "{trace}");
        }
    }
    assert!(
        refused > 50 && rescued > 10 && forgotten > 5,
        "{refused} refused, {rescued} rescued, {forgotten} forgotten"
    );
}
