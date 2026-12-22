use super::*;
use crate::runtime::Runtime;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::Mutex;
use std::thread;
use std::time::Duration;
use tell_core::asr::AsrError;

const PROMPT: Duration = Duration::from_secs(5);

/// Reports every decode and answers only once the test releases it.
struct Blocking {
    entered: Sender<()>,
    release: Mutex<Receiver<()>>,
    reply: &'static str,
}

impl AsrEngine for Blocking {
    fn name(&self) -> String {
        "blocking".into()
    }
    fn transcribe(&self, _: &[f32], _: u32) -> std::result::Result<String, AsrError> {
        self.entered.send(()).unwrap();
        // A failed test drops the sender and must not leave this thread behind.
        let _ = self.release.lock().unwrap().recv();
        assert!(self.reply != "panic", "injected");
        Ok(self.reply.into())
    }
}

struct Phone {
    dir: TempDir,
    runtime: Runtime<Blocking>,
}

impl Phone {
    fn new() -> Self {
        Self {
            dir: tempdir().unwrap(),
            runtime: Runtime::new(),
        }
    }

    fn call(&self, args: Value) -> Result<Value> {
        self.runtime.request(
            self.dir.path(),
            serde_json::from_value(args).unwrap(),
            |model, _| Ok(model.as_ref().ok_or("model")?),
        )
    }

    fn install(&self, reply: &'static str) -> (Receiver<()>, Sender<()>) {
        let (entered, started) = channel();
        let (finish, release) = channel();
        let engine = Blocking {
            entered,
            release: Mutex::new(release),
            reply,
        };
        let mut engine = Some(engine);
        // The slot can only be filled by a request that transcribes.
        let missing = json!({"op":"decode","id":"rec-none","clean":true});
        assert_eq!(self.call(missing), Err("session"));
        let id = self.record();
        let load = json!({"op":"decode","id":id,"clean":true});
        let loaded = self.runtime.request(
            self.dir.path(),
            serde_json::from_value(load).unwrap(),
            |slot, _| {
                *slot = engine.take();
                Err("model")
            },
        );
        assert_eq!(loaded, Err("model"));
        fs::remove_file(self.dir.path().join(format!("recordings/{id}.wav"))).unwrap();
        (started, finish)
    }

    fn record(&self) -> String {
        let id = self.id(json!({"op":"begin"}));
        self.runtime.append(&id, &[2500; 16000]).unwrap();
        self.call(json!({"op":"seal","id":id,"interrupted":false}))
            .unwrap();
        id
    }

    fn meeting(&self) -> String {
        let id = self.id(json!({"op":"meetingStart","consent":"chat"}));
        self.runtime.append(&id, &[2500; 16000]).unwrap();
        self.call(json!({"op":"meetingStop","id":id})).unwrap();
        id
    }

    fn id(&self, args: Value) -> String {
        self.call(args).unwrap()["id"].as_str().unwrap().to_owned()
    }
}

/// Runs `op` on another thread and fails when it has to wait for the decoder.
/// `release` is dropped on failure, which ends the blocked recognition.
fn promptly<T: Send>(release: Sender<()>, op: impl FnOnce() -> T + Send) -> (Sender<()>, T) {
    thread::scope(|scope| {
        let (done, result) = channel();
        let worker = scope.spawn(move || done.send(op()));
        match result.recv_timeout(PROMPT) {
            Ok(value) => (release, value),
            Err(RecvTimeoutError::Disconnected) => {
                drop(release);
                std::panic::resume_unwind(worker.join().unwrap_err())
            }
            Err(RecvTimeoutError::Timeout) => {
                drop(release);
                panic!("waited for a running recognition");
            }
        }
    })
}

#[derive(Default)]
struct Model {
    words: Vec<String>,
    snippets: Vec<(String, String)>,
    pending: Vec<String>,
    meetings: Vec<String>,
}

/// One random library or recorder action against the real store and the model.
fn step(phone: &Phone, model: &mut Model, choice: u64, n: usize) {
    match choice {
        0 => {
            let word = format!("Wort{n}");
            phone.call(json!({"op":"addWord","word":word})).unwrap();
            model.words.push(word);
        }
        1 if !model.words.is_empty() => {
            let word = model.words.remove(n % model.words.len());
            phone.call(json!({"op":"removeWord","word":word})).unwrap();
        }
        2 => {
            let (trigger, text) = (format!("kurz {n}"), format!("Text {n}"));
            phone
                .call(json!({"op":"saveSnippet","trigger":trigger,"text":text}))
                .unwrap();
            model.snippets.push((trigger, text));
        }
        3 => model.pending.push(phone.record()),
        4 => model.meetings.push(phone.meeting()),
        5 if !model.meetings.is_empty() => {
            let id = model.meetings.remove(n % model.meetings.len());
            phone.call(json!({"op":"meetingDelete","id":id})).unwrap();
        }
        _ => {}
    }
    let library = phone.call(json!({"op":"library"})).unwrap();
    let strings = |list: &Value, key: &str| {
        let mut all: Vec<_> = list
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v[key].as_str().unwrap().to_owned())
            .collect();
        all.sort();
        all
    };
    let sorted = |list: &[String]| {
        let mut all = list.to_vec();
        all.sort();
        all
    };
    let mut words: Vec<String> = serde_json::from_value(library["words"].clone()).unwrap();
    words.sort();
    assert_eq!(words, sorted(&model.words));
    let triggers: Vec<_> = model.snippets.iter().map(|s| s.0.clone()).collect();
    assert_eq!(strings(&library["snippets"], "trigger"), sorted(&triggers));
    assert_eq!(strings(&library["pending"], "id"), sorted(&model.pending));
    let meetings = phone.call(json!({"op":"meetingList"})).unwrap();
    assert_eq!(
        strings(&meetings["meetings"], "id"),
        sorted(&model.meetings)
    );
    for id in &model.meetings {
        phone.call(json!({"op":"meetingDetail","id":id})).unwrap();
    }
}

#[test]
fn library_and_recorder_stay_usable_during_a_recognition() {
    for seed in 1..=12u64 {
        let phone = Phone::new();
        let (started, release) = phone.install("Fertig.");
        let meeting = seed % 2 == 0;
        let mut model = Model::default();
        let (op, id) = if meeting {
            ("meetingTranscribe", phone.meeting())
        } else {
            ("decode", phone.record())
        };
        if meeting {
            model.meetings.push(id.clone());
        } else {
            model.pending.push(id.clone());
        }
        let mut request = json!({"op":op,"id":id});
        if !meeting {
            request["clean"] = json!(true);
        }
        let (result, mut model) = thread::scope(|scope| {
            let recognition = scope.spawn(|| phone.call(request));
            started.recv_timeout(PROMPT).unwrap();
            let (release, model) = promptly(release, || {
                let mut rng = seed;
                for n in 0..25 {
                    rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
                    let mut choice = (rng >> 32) % 7;
                    // The meeting being transcribed stays; see the test below.
                    if choice == 5 && meeting {
                        choice = 6;
                    }
                    step(&phone, &mut model, choice, n);
                }
                model
            });
            assert!(!recognition.is_finished());
            release.send(()).unwrap();
            (recognition.join().unwrap().unwrap(), model)
        });
        let library = phone.call(json!({"op":"library"})).unwrap();
        if meeting {
            assert_eq!(result["status"], "complete");
            assert_eq!(result["segments"][0]["text"], "Fertig.");
            assert_eq!(library["entries"], json!([]));
        } else {
            assert_eq!(library["entries"], json!([{"id":id,"text":"Fertig."}]));
            model.pending.retain(|other| *other != id);
        }
        step(&phone, &mut model, 6, 0);
    }
}

#[test]
fn a_repeated_request_waits_and_never_decodes_twice() {
    let phone = Phone::new();
    let (started, release) = phone.install("Einmal.");
    let id = phone.record();
    let request = json!({"op":"decode","id":id,"clean":true});
    thread::scope(|scope| {
        let first = scope.spawn(|| phone.call(request.clone()));
        started.recv_timeout(PROMPT).unwrap();
        let second = scope.spawn(|| phone.call(request.clone()));
        release.send(()).unwrap();
        assert_eq!(first.join().unwrap().unwrap()["text"], "Einmal.");
        // Without the decoder lock this call would wait for a second release.
        drop(release);
        assert_eq!(second.join().unwrap(), Err("session"));
    });
    assert!(started.try_recv().is_err());
}

#[test]
fn a_meeting_being_transcribed_cannot_be_deleted_or_recorded() {
    let phone = Phone::new();
    let (started, release) = phone.install("Protokoll.");
    let id = phone.meeting();
    thread::scope(|scope| {
        let job = scope.spawn(|| phone.call(json!({"op":"meetingTranscribe","id":id})));
        started.recv_timeout(PROMPT).unwrap();
        let (release, ()) = promptly(release, || {
            for op in ["meetingDelete", "meetingResume", "meetingStop"] {
                assert_eq!(phone.call(json!({"op":op,"id":id})), Err("busy"), "{op}");
            }
        });
        release.send(()).unwrap();
        assert_eq!(job.join().unwrap().unwrap()["status"], "complete");
    });
    phone.call(json!({"op":"meetingDelete","id":id})).unwrap();
    let list = phone.call(json!({"op":"meetingList"})).unwrap();
    assert_eq!(list["meetings"], json!([]));
}

#[test]
fn unload_waits_for_the_decoder_and_recovers_it_after_a_panic() {
    let phone = Phone::new();
    let (started, release) = phone.install("panic");
    let id = phone.record();
    let request = json!({"op":"decode","id":id,"clean":true});
    thread::scope(|scope| {
        let job = scope.spawn(|| phone.call(request.clone()));
        started.recv_timeout(PROMPT).unwrap();
        let unload = scope.spawn(|| phone.runtime.unload());
        let (release, library) = promptly(release, || phone.call(json!({"op":"library"})));
        assert_eq!(library.unwrap()["pending"][0]["id"], id);
        assert!(!unload.is_finished());
        release.send(()).unwrap();
        assert!(job.join().is_err());
        unload.join().unwrap();
    });
    let (_started, release) = phone.install("Gerettet.");
    release.send(()).unwrap();
    assert_eq!(phone.call(request).unwrap()["text"], "Gerettet.");
}
