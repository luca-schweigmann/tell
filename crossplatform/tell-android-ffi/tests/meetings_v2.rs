//! Model-based tests for meetings on Android: random command sequences run
//! against the real store and a small model of what must be true.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Value};
use std::{fs, path::Path, path::PathBuf};
use tell_android_ffi::{
    sync::{self, Outgoing, Permit, Platform},
    Tell,
};
use tell_core::asr::MockAsr;
use tell_win::sync::{SyncEnvelope, SyncPairing};
use tempfile::{tempdir, TempDir};
use url::Url;
use zeroize::Zeroizing;

type Result<T> = std::result::Result<T, &'static str>;

/// Reproducible choices without another dependency.
struct Dice(u64);

impl Dice {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
}

/// Stands in for the Android keystore. Any relay request is a failure: these
/// tests only export and import packets.
struct Keystore;

impl Platform for Keystore {
    fn wrap(&mut self, secret: &[u8]) -> Result<Vec<u8>> {
        Ok(secret.iter().map(|b| b ^ 0x5a).collect())
    }
    fn unwrap(&mut self, wrapped: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        Ok(Zeroizing::new(wrapped.iter().map(|b| b ^ 0x5a).collect()))
    }
    fn request(&mut self, _: &Url, _: &str, _: Option<&[u8]>, _: Permit) -> Result<(u16, Vec<u8>)> {
        panic!("no test may reach the relay")
    }
    fn send(&mut self, _: &Outgoing, _: Permit) -> Result<u16> {
        panic!("every switch is off")
    }
}

struct Phone {
    dir: TempDir,
    tell: Option<Tell>,
    pairing: SyncPairing,
}

impl Phone {
    fn new() -> Self {
        let dir = tempdir().unwrap();
        let tell = Some(Tell::open(dir.path()).unwrap());
        let mut keystore = Keystore;
        let create = json!({"op":"syncCreate","relay":null}).to_string();
        sync::command(dir.path(), &create, &mut keystore).unwrap();
        let qr = json!({"op":"syncQr"}).to_string();
        let uri = sync::command(dir.path(), &qr, &mut keystore).unwrap()["uri"].clone();
        let pairing = SyncPairing::from_uri(uri.as_str().unwrap()).unwrap();
        Self { dir, tell, pairing }
    }

    fn home(&self) -> &Path {
        self.dir.path()
    }

    fn file(&self, id: &str, extension: &str) -> PathBuf {
        self.home().join(format!("data/meetings/{id}.{extension}"))
    }

    fn call(&mut self, command: Value) -> Result<Value> {
        let request = serde_json::from_value(command).unwrap();
        let tell = self.tell.as_mut().unwrap();
        tell.request(request, |_| panic!("unexpected recognition"))
    }

    fn ok(&mut self, command: Value) -> Value {
        let shown = command.to_string();
        self.call(command)
            .unwrap_or_else(|e| panic!("{shown}: {e}"))
    }

    fn on(&mut self, op: &str, id: &str) -> Value {
        self.ok(json!({"op":op,"id":id}))
    }

    fn start(&mut self, profile: &str, only: bool) -> String {
        let begin = json!({"op":"meetingStart","title":"Plan","consent":"verbal",
            "privacy_profile":profile,"local_only":only});
        self.ok(begin)["id"].as_str().unwrap().into()
    }

    fn append(&mut self, id: &str, pcm: &[i16]) {
        self.tell.as_mut().unwrap().append(id, pcm).unwrap();
    }

    fn transcribe(&mut self, id: &str) {
        let engine = MockAsr::text("Gesprochener Text.");
        let request = json!({"op":"meetingTranscribe","id":id});
        let request = serde_json::from_value(request).unwrap();
        let tell = self.tell.as_mut().unwrap();
        let done = tell.request(request, |_| Ok(&engine)).unwrap();
        assert_eq!(done["status"], "complete");
    }

    /// The process ends without a stop. Only files survive.
    fn die(&mut self) {
        self.tell = None;
        self.tell = Some(Tell::open(self.dir.path()).unwrap());
    }

    fn sync(&self, command: Value) -> Value {
        sync::command(self.home(), &command.to_string(), &mut Keystore).unwrap()
    }

    fn export(&self) -> Vec<Value> {
        let blobs = self.sync(json!({"op":"syncExport"}))["blobs"].clone();
        blobs.as_array().unwrap().clone()
    }

    fn import(&self, serial: u8, records: Vec<Value>) {
        let bundle = json!({"id":format!("b-{serial}"),"device":"mac","records":records});
        let bytes = serde_json::to_vec(&bundle).unwrap();
        let sealed = SyncEnvelope::seal_payload(&bytes, &self.pairing.key).unwrap();
        let name = format!("{serial:032x}.tsb");
        self.sync(
            json!({"op":"syncImport","blobs":[{"name":name,"data":STANDARD.encode(sealed)}]}),
        );
    }

    fn opened(&self, blob: &Value) -> String {
        let bytes = STANDARD.decode(blob["data"].as_str().unwrap()).unwrap();
        let envelope = SyncEnvelope::open(&bytes, &self.pairing.key).unwrap();
        let payloads: String = envelope
            .records
            .iter()
            .filter_map(|r| r.payload.as_ref())
            .map(|p| String::from_utf8_lossy(p).into_owned())
            .collect();
        serde_json::to_string(&envelope).unwrap() + &payloads
    }
}

fn record(kind: &str, id: &str, counter: u64, payload: Value) -> Value {
    json!({"key":{"kind":kind,"id":id},"version":{"counter":counter,"device":"mac"},
        "op":format!("mac:{counter}"),"profile":"privat",
        "payload":STANDARD.encode(payload.to_string())})
}

fn texts(notes: &Value, list: &str) -> Vec<String> {
    let items = notes[list].as_array().unwrap().iter();
    items.map(|i| i["text"].as_str().unwrap().into()).collect()
}

/// One random edit of the notes, tasks, decisions or people of a meeting.
fn edit(phone: &mut Phone, id: &str, dice: &mut Dice, step: usize) {
    let word = format!("privat-{step}");
    let notes = phone.on("meetingNotes", id);
    let list = ["tasks", "decisions"][dice.below(2)];
    let item = notes[list][0]["id"].clone();
    let command = match dice.below(7) {
        0 => json!({"op":"meetingSetNotes","id":id,"text":word}),
        1 => json!({"op":"meetingSetParticipants","id":id,"names":[word]}),
        2 => json!({"op":"meetingAddTask","id":id,"text":word}),
        3 => json!({"op":"meetingAddDecision","id":id,"text":word}),
        _ if item.is_null() => return,
        4 => json!({"op":"meetingEditItem","id":id,"item":item,"text":word}),
        5 if list == "tasks" => json!({"op":"meetingCheckTask","id":id,"item":item,"done":true}),
        _ => json!({"op":"meetingRemoveItem","id":id,"item":item}),
    };
    phone.ok(command);
}

// Invariant 1: once set, the lock holds through everything that can happen to
// a meeting, and nothing of it is ever exported.
#[test]
fn a_privacy_lock_is_never_loosened_and_exports_zero_bytes() {
    let locks = [
        ("lokal", false),
        ("point", false),
        ("kunde", false),
        ("privat", true),
        ("genai", true),
    ];
    for (seed, (profile, only)) in locks.into_iter().enumerate() {
        let mut dice = Dice(0x9e37_79b9 + seed as u64);
        let mut phone = Phone::new();
        let id = phone.start(profile, only);
        let mut live = true;
        for step in 0..60 {
            match dice.below(8) {
                0..=2 => edit(&mut phone, &id, &mut dice, step),
                3 if live => {
                    phone.append(&id, &[2500; 800]);
                    let mark = json!({"op":"meetingMark","id":id,"text":"privat-marker"});
                    phone.ok(mark);
                }
                4 if live => {
                    phone.on("meetingPause", &id);
                    live = false;
                }
                5 if live => {
                    phone.on("meetingStop", &id);
                    live = false;
                }
                6 => {
                    phone.die();
                    live = false;
                }
                // A damaged or foreign rewrite of the metadata asks for less.
                7 if !live => {
                    let path = phone.file(&id, "json");
                    let mut meta: Value =
                        serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
                    meta["privacy_profile"] = json!("privat");
                    meta["local_only"] = json!(false);
                    fs::write(path, meta.to_string()).unwrap();
                }
                _ if !live => {
                    phone.on("meetingResume", &id);
                    live = true;
                }
                _ => {}
            }
            let shown = phone.on("meetingDetail", &id);
            assert_eq!(shown["local_only"], true, "{profile} after step {step}");
            let listed = phone.ok(json!({"op":"meetingList"}));
            assert_eq!(listed["meetings"][0]["local_only"], true);
            assert!(phone.export().is_empty(), "{profile} after step {step}");
        }
        if !live {
            phone.on("meetingResume", &id);
        }
        phone.append(&id, &[2500; 16_000]);
        phone.on("meetingStop", &id);
        phone.transcribe(&id);
        assert_eq!(phone.on("meetingDetail", &id)["local_only"], true);
        assert!(phone.export().is_empty(), "{profile} when complete");
        phone.on("meetingDelete", &id);
        assert!(phone.export().is_empty(), "{profile} when deleted");
        assert!(!phone.file(&id, "notes").exists());
        assert!(!phone.file(&id, "pcm").exists());
    }
}

// Without this, the zero above could come from an export that never works.
#[test]
fn an_open_meeting_is_exported_without_its_local_notes() {
    let mut phone = Phone::new();
    let id = phone.start("privat", false);
    phone.append(&id, &[2500; 16_000]);
    phone.ok(json!({"op":"meetingSetNotes","id":id,"text":"privat-notiz"}));
    phone.ok(json!({"op":"meetingAddTask","id":id,"text":"privat-aufgabe"}));
    phone.on("meetingStop", &id);
    phone.transcribe(&id);
    let blobs = phone.export();
    assert_eq!(blobs.len(), 1);
    let sent = phone.opened(&blobs[0]);
    assert!(sent.contains("Gesprochener Text."));
    assert!(!sent.contains("privat-"));
}

// Invariant 2: every sample accepted by the core is in the file exactly once,
// in order, whatever interrupts the recording.
#[test]
fn accepted_samples_are_kept_exactly_once_through_every_interruption() {
    for seed in 1..=12 {
        let mut dice = Dice(0x51ed_270b * seed);
        let mut phone = Phone::new();
        let id = phone.start("lokal", false);
        let mut accepted: Vec<i16> = Vec::new();
        let mut live = true;
        for step in 0..80 {
            match dice.below(10) {
                0..=3 if live => {
                    // Distinct values show repeats, gaps and reordering.
                    let next = accepted.len();
                    let block: Vec<_> = (next..next + 1 + dice.below(700))
                        .map(|i| (i % 32_749) as i16)
                        .collect();
                    phone.append(&id, &block);
                    accepted.extend(block);
                }
                4 if live => {
                    phone.on("meetingPause", &id);
                    live = false;
                    let late = phone.tell.as_mut().unwrap().append(&id, &[7; 10]);
                    assert_eq!(late, Err("session"));
                }
                5 if live => {
                    phone.on("meetingStop", &id);
                    live = false;
                }
                6 if live => {
                    let again = phone.call(json!({"op":"meetingResume","id":id}));
                    assert_eq!(again, Err("busy"));
                }
                7 => {
                    phone.die();
                    if live && dice.below(2) == 0 {
                        // The power went while half a sample was written.
                        let mut raw = fs::read(phone.file(&id, "pcm")).unwrap();
                        raw.truncate(accepted.len() * 2);
                        raw.push(0x7f);
                        fs::write(phone.file(&id, "pcm"), raw).unwrap();
                    }
                    let status = phone.on("meetingDetail", &id)["status"].clone();
                    assert!(!live || status == "interrupted");
                    live = false;
                }
                8 => edit(&mut phone, &id, &mut dice, step),
                _ if !live => {
                    phone.on("meetingResume", &id);
                    live = true;
                }
                _ => {}
            }
            let raw = fs::read(phone.file(&id, "pcm")).unwrap();
            let (stored, _torn) = raw.as_chunks::<2>();
            let stored: Vec<_> = stored.iter().copied().map(i16::from_le_bytes).collect();
            assert!(stored == accepted, "seed {seed}, step {step}");
            let shown = phone.on("meetingDetail", &id)["duration_sec"].clone();
            if !live {
                assert_eq!(shown, json!(accepted.len() as f64 / 16_000.));
            }
        }
    }
}

#[derive(Default)]
struct Written {
    text: String,
    people: Vec<String>,
    tasks: Vec<(String, bool)>,
    decisions: Vec<String>,
}

fn check(phone: &mut Phone, id: &str, want: &Written) {
    let notes = phone.on("meetingNotes", id);
    assert_eq!(notes["text"], json!(want.text));
    assert_eq!(notes["participants"], json!(want.people));
    let tasks: Vec<_> = notes["tasks"].as_array().unwrap().iter().collect();
    let tasks: Vec<_> = tasks
        .iter()
        .map(|t| {
            let text = t["text"].as_str().unwrap().to_owned();
            (text, t["done"].as_bool().unwrap())
        })
        .collect();
    assert_eq!(tasks, want.tasks);
    assert_eq!(texts(&notes, "decisions"), want.decisions);
    assert_eq!(notes["synced_notes"], json!(["Vom Mac"]));
}

fn from_mac(id: &str, counter: u64, title: &str) -> Value {
    let meta = json!({
        "attendees":[{"name":"Anna Beispiel <anna@example.org>","email":"anna@example.org"},
            {"name":"ben@example.org"}],
        "notes":[{"id":"n1","text":"Vom Mac","typedAtOffset":3}]
    });
    let meeting = json!({"id":id,"started":5,"title":title,"profile":"privat",
        "segments":[],"meta":meta.to_string()});
    record("meeting", id, counter, meeting)
}

// Invariant 3: what was written stays, across restarts and received versions,
// and never touches the notes that arrived through the sync.
#[test]
fn notes_survive_reloads_and_never_collide_with_synced_notes() {
    for seed in 1..=6 {
        let mut dice = Dice(0x2545_f491 * seed);
        let mut phone = Phone::new();
        let note = json!({"id":"m-1/n","title":"Notiz","text":"Gemeinsame Notiz",
            "meetingID":"m-1","profile":"privat"});
        phone.import(
            1,
            vec![
                from_mac("m-1", 3, "Runde"),
                record("meetingNote", "m-1/n", 3, note),
            ],
        );
        let shared = phone.sync(json!({"op":"syncTexts"}));
        assert_eq!(shared["texts"][0]["text"], "Gemeinsame Notiz");
        let settled = phone.export().len();
        let mut want = Written {
            people: vec!["Anna Beispiel".into()],
            ..Default::default()
        };
        check(&mut phone, "m-1", &want);
        let mut serial = 1;
        for step in 0..60 {
            let word = format!("Eintrag {step}");
            let notes = phone.on("meetingNotes", "m-1");
            let task = dice.below(want.tasks.len().max(1));
            let decision = dice.below(want.decisions.len().max(1));
            match dice.below(10) {
                0 => {
                    phone.ok(json!({"op":"meetingSetNotes","id":"m-1","text":word}));
                    want.text = word;
                }
                1 => {
                    let names = ["Cem", "  Dana <dana@example.org>", "eva@example.org", " "];
                    phone.ok(json!({"op":"meetingSetParticipants","id":"m-1","names":names}));
                    want.people = vec!["Cem".into(), "Dana".into()];
                }
                2 => {
                    phone.ok(json!({"op":"meetingAddTask","id":"m-1","text":word}));
                    want.tasks.push((word, false));
                }
                3 => {
                    phone.ok(json!({"op":"meetingAddDecision","id":"m-1","text":word}));
                    want.decisions.push(word);
                }
                4 if !want.tasks.is_empty() => {
                    let done = !want.tasks[task].1;
                    let item = &notes["tasks"][task]["id"];
                    let check = json!({"op":"meetingCheckTask","id":"m-1","item":item,"done":done});
                    phone.ok(check);
                    want.tasks[task].1 = done;
                }
                5 if !want.tasks.is_empty() => {
                    let item = &notes["tasks"][task]["id"];
                    phone.ok(json!({"op":"meetingRemoveItem","id":"m-1","item":item}));
                    want.tasks.remove(task);
                }
                6 if !want.decisions.is_empty() => {
                    let item = &notes["decisions"][decision]["id"];
                    let edit = json!({"op":"meetingEditItem","id":"m-1","item":item,"text":word});
                    phone.ok(edit);
                    want.decisions[decision] = word;
                }
                7 => {
                    serial += 1;
                    let title = format!("Runde {serial}");
                    phone.import(serial, vec![from_mac("m-1", 3 + u64::from(serial), &title)]);
                    assert_eq!(phone.on("meetingDetail", "m-1")["title"], title);
                }
                _ => phone.die(),
            }
            check(&mut phone, "m-1", &want);
            assert_eq!(phone.sync(json!({"op":"syncTexts"})), shared);
            assert_eq!(phone.export().len(), settled, "a local note was queued");
        }
        let raw = fs::read_to_string(phone.file("m-1", "notes")).unwrap();
        assert!(!raw.contains('@'));
        let gone = json!({"key":{"kind":"meeting","id":"m-1"},
            "version":{"counter":200,"device":"mac"},"op":"mac:200"});
        phone.import(serial + 1, vec![gone]);
        assert!(!phone.file("m-1", "notes").exists());
    }
}

#[test]
fn notes_refuse_empty_items_unknown_items_and_deleted_meetings() {
    let mut phone = Phone::new();
    let id = phone.start("lokal", false);
    let blank = json!({"op":"meetingAddTask","id":id,"text":" \n"});
    assert_eq!(phone.call(blank), Err("request"));
    let notes = phone.ok(json!({"op":"meetingAddDecision","id":id,"text":"Los"}));
    let decision = notes["decisions"][0]["id"].clone();
    let check = json!({"op":"meetingCheckTask","id":id,"item":decision,"done":true});
    assert_eq!(phone.call(check), Err("changed"));
    phone.on("meetingStop", &id);
    phone.on("meetingDelete", &id);
    for op in ["meetingNotes", "meetingDetail"] {
        assert_eq!(phone.call(json!({"op":op,"id":id})), Err("meeting"));
    }
    let late = json!({"op":"meetingSetNotes","id":id,"text":"zu spät"});
    assert_eq!(phone.call(late), Err("meeting"));
    assert!(!phone.file(&id, "notes").exists());
}
