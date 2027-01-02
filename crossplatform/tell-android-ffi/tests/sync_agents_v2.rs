//! Model-based tests for everything that leaves the phone on its own: the
//! dictation vault, the profile vault and the user's webhook. Driven through
//! the JSON commands Kotlin sends, against a relay and an agent in memory.
use bip39::Mnemonic;
use hkdf::Hkdf;
use serde_json::{json, Value};
use sha2::Sha256;
use std::{
    cell::{Cell, RefCell},
    collections::{BTreeMap, VecDeque},
    fs,
    net::IpAddr,
    path::{Path, PathBuf},
    rc::Rc,
};
use tell_android_ffi::{
    sync::{self, Outgoing, Permit, Platform},
    Tell,
};
use tell_core::{asr::MockAsr, webhooks::signature};
use tell_win::sync::{SyncEnvelope, SyncKey, SyncPairing};
use tempfile::{tempdir, TempDir};
use url::Url;
use zeroize::Zeroizing;

type Result<T> = std::result::Result<T, &'static str>;

const AGENT: &str = "https://agent.example.org/tell?from=phone";
const LANES: [&str; 2] = ["dictations-v1", "profiles-v1"];

struct Dice(u64);

impl Dice {
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 % n as u64) as usize
    }
}

fn pairing(uri: &str) -> SyncPairing {
    SyncPairing::from_uri(uri).unwrap()
}

/// The key of a side vault, derived here from the words and not by the code
/// under test: a peer has nothing else.
fn side(uri: &str, vault: &str) -> SyncKey {
    let words = uri.strip_prefix("tell-sync://v1/").unwrap();
    let words = words.split('?').next().unwrap().replace('-', " ");
    let root = Mnemonic::parse_normalized(&words)
        .unwrap()
        .to_entropy_array()
        .0;
    let mut derived = [0; 16];
    Hkdf::<Sha256>::new(Some(b"tell-sync/v2"), &root[..16])
        .expand(vault.as_bytes(), &mut derived)
        .unwrap();
    let words: Vec<_> = Mnemonic::from_entropy(&derived).unwrap().words().collect();
    pairing(&format!("tell-sync://v1/{}", words.join("-"))).key
}

#[derive(Default)]
struct Shelf {
    seq: u64,
    blobs: Vec<(u64, String, Vec<u8>)>,
}

#[derive(Clone, Debug)]
struct Post {
    url: String,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
}

impl Post {
    fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap()
    }
}

type Hook = Box<dyn FnOnce()>;

/// The internet: one relay and one agent. Knows only what was transmitted.
#[derive(Default)]
struct World {
    shelves: RefCell<BTreeMap<String, Shelf>>,
    /// Every relay request as "METHOD vault".
    relay: RefCell<Vec<String>>,
    /// Bodies the relay received for a dictation vault, or the agent received.
    uploads: RefCell<Vec<(String, Vec<u8>)>>,
    posts: RefCell<Vec<Post>>,
    /// Connections opened to the agent, with or without a body.
    connected: Cell<usize>,
    /// A name lookup is traffic too.
    lookups: Cell<usize>,
    answers: RefCell<VecDeque<Result<u16>>>,
    /// Fails relay requests whose log line contains the text.
    broken: RefCell<Option<String>>,
    resolved: RefCell<Vec<IpAddr>>,
    /// The address each connection to the agent really went to.
    reached: RefCell<Vec<IpAddr>>,
    /// Runs while the name is resolved, or once the connection stands.
    during_lookup: RefCell<Option<Hook>>,
    during_connect: RefCell<Option<Hook>>,
    /// What the name resolves to right after the running lookup.
    rebind: RefCell<Option<IpAddr>>,
}

impl World {
    fn relay(&self, method: &str, url: &Url, body: Option<&[u8]>) -> (u16, Vec<u8>) {
        assert_eq!(url.host_str(), Some("sync.usetell.app"));
        let parts: Vec<_> = url.path().split('/').skip(1).collect();
        let ["v1", "vault", vault, "blobs", rest @ ..] = parts.as_slice() else {
            panic!("{url}")
        };
        let line = format!("{method} {vault}");
        self.relay.borrow_mut().push(line.clone());
        if matches!(&*self.broken.borrow(), Some(part) if line.contains(part)) {
            return (503, vec![]);
        }
        let mut shelves = self.shelves.borrow_mut();
        let shelf = shelves.entry(vault.to_string()).or_default();
        match (method, rest, body) {
            ("GET", [], None) => {
                let query: BTreeMap<_, _> = url.query_pairs().collect();
                let after: u64 = query["after"].parse().unwrap();
                let left = shelf.blobs.iter().filter(|(seq, ..)| *seq > after);
                let page: Vec<_> = left.clone().take(3).collect();
                let next = page.last().map_or(after, |(seq, ..)| *seq);
                let items: Vec<_> = page
                    .iter()
                    .map(|(seq, name, b)| json!({"seq":seq.to_string(),"name":name,"size":b.len()}))
                    .collect();
                let more = left.count() > items.len();
                let page = json!({"items":items,"next":next.to_string(),"more":more});
                (200, page.to_string().into())
            }
            ("GET", [name], None) => match shelf.blobs.iter().find(|(_, n, _)| n == name) {
                Some((.., blob)) => (200, blob.clone()),
                None => (404, vec![]),
            },
            ("PUT", [name], Some(blob)) => {
                assert!(blob.starts_with(b"TSB1"));
                if shelf.blobs.iter().any(|(_, n, b)| n == name && b != blob) {
                    return (409, vec![]);
                }
                shelf.seq += 1;
                shelf.blobs.push((shelf.seq, name.to_string(), blob.into()));
                let ack = json!({"seq":shelf.seq.to_string()});
                (201, ack.to_string().into())
            }
            ("DELETE", [], Some(body)) => {
                let body: Value = serde_json::from_slice(body).unwrap();
                let names = body["names"].as_array().unwrap();
                assert!(!names.is_empty() && names.len() <= 1000);
                shelf.blobs.retain(|(_, n, _)| !names.contains(&json!(n)));
                (200, vec![])
            }
            _ => panic!("{line}"),
        }
    }

    fn put(&self, key: &SyncKey, payload: &[u8]) {
        let blob = SyncEnvelope::seal_payload(payload, key).unwrap();
        let mut shelves = self.shelves.borrow_mut();
        let shelf = shelves.entry(key.vault_id()).or_default();
        shelf.seq += 1;
        let name = format!("{:032x}.tsb", shelf.seq + 0xabc000);
        shelf.blobs.push((shelf.seq, name, blob));
    }

    fn open(&self, key: &SyncKey) -> Vec<Value> {
        let shelves = self.shelves.borrow();
        let blobs = shelves
            .get(&key.vault_id())
            .into_iter()
            .flat_map(|s| &s.blobs);
        blobs
            .map(|(.., b)| {
                serde_json::from_slice(&SyncEnvelope::open_payload(b, key).unwrap()).unwrap()
            })
            .collect()
    }

    /// Everything that happened on any wire so far.
    fn traffic(&self) -> (usize, usize, usize) {
        let relay = self.relay.borrow().len();
        (relay, self.connected.get(), self.lookups.get())
    }
}

/// The phone's platform: a keystore stand-in and a line into the world.
struct Line(Rc<World>);

impl Platform for Line {
    fn wrap(&mut self, secret: &[u8]) -> Result<Vec<u8>> {
        Ok(secret.iter().map(|b| b ^ 0x5a).collect())
    }
    fn unwrap(&mut self, wrapped: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        Ok(Zeroizing::new(wrapped.iter().map(|b| b ^ 0x5a).collect()))
    }
    fn request(
        &mut self,
        url: &Url,
        _: &str,
        up: Option<&[u8]>,
        permit: Permit,
    ) -> Result<(u16, Vec<u8>)> {
        if up.is_some() && !permit() {
            return Err("withheld");
        }
        let method = if up.is_some() { "PUT" } else { "GET" };
        Ok(self.0.relay(method, url, up))
    }
    fn send(&mut self, request: &Outgoing, permit: Permit) -> Result<u16> {
        let relay = request.url.host_str() == Some("sync.usetell.app");
        if relay {
            assert!(request.addresses.is_none());
        } else {
            self.0.connected.set(self.0.connected.get() + 1);
            // Without addresses the platform asks the resolver again.
            let now = self.0.resolved.borrow();
            let ip = request.addresses.unwrap_or(&now)[0];
            self.0.reached.borrow_mut().push(ip);
        }
        if request.method != "DELETE" {
            let hook = self.0.during_connect.borrow_mut().take();
            if let Some(hook) = hook {
                hook();
            }
        }
        if !permit() {
            return Err("withheld");
        }
        if relay {
            if request.method == "PUT" {
                let vault = request.url.path().split('/').nth(3).unwrap().to_owned();
                let mut uploads = self.0.uploads.borrow_mut();
                uploads.push((vault, request.body.into()));
            }
            return Ok(self
                .0
                .relay(request.method, request.url, Some(request.body))
                .0);
        }
        assert_eq!(request.method, "POST");
        assert_eq!(request.seconds, 10);
        let headers = request.headers.iter();
        self.0.posts.borrow_mut().push(Post {
            url: request.url.to_string(),
            headers: headers
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
            body: request.body.into(),
        });
        self.0.answers.borrow_mut().pop_front().unwrap_or(Ok(204))
    }
    fn resolve(&mut self, host: &str, port: u16) -> Result<Vec<IpAddr>> {
        assert_eq!((host, port), ("agent.example.org", 443));
        self.0.lookups.set(self.0.lookups.get() + 1);
        let hook = self.0.during_lookup.borrow_mut().take();
        if let Some(hook) = hook {
            hook();
        }
        let found = self.0.resolved.borrow().clone();
        if let Some(ip) = self.0.rebind.borrow_mut().take() {
            *self.0.resolved.borrow_mut() = vec![ip];
        }
        Ok(found)
    }
}

#[derive(Clone)]
struct Phone {
    dir: Rc<TempDir>,
    tell: Rc<RefCell<Tell>>,
    world: Rc<World>,
}

impl Phone {
    fn new(world: &Rc<World>) -> Self {
        let dir = tempdir().unwrap();
        let tell = Tell::open(dir.path()).unwrap();
        Self {
            dir: Rc::new(dir),
            tell: Rc::new(RefCell::new(tell)),
            world: world.clone(),
        }
    }

    fn paired() -> Self {
        let world = World::default();
        world.resolved.borrow_mut().push([93, 184, 215, 14].into());
        let phone = Self::new(&Rc::new(world));
        phone.sync(json!({"op":"syncCreate"}));
        phone
    }

    fn home(&self) -> &Path {
        self.dir.path()
    }

    fn try_sync(&self, command: Value) -> Result<Value> {
        let mut line = Line(self.world.clone());
        sync::command(self.home(), &command.to_string(), &mut line)
    }

    fn sync(&self, command: Value) -> Value {
        let shown = command.to_string();
        self.try_sync(command)
            .unwrap_or_else(|e| panic!("{shown}: {e}"))
    }

    fn local(&self, command: Value, says: &str) -> Result<Value> {
        let request = serde_json::from_value(command).unwrap();
        let engine = MockAsr::text(says);
        self.tell.borrow_mut().request(request, |_| Ok(&engine))
    }

    fn incognito(&self, on: bool) {
        self.local(json!({"op":"setIncognito","on":on}), "")
            .unwrap();
    }

    fn dictate(&self, says: &str) -> Value {
        let begun = self.local(json!({"op":"begin"}), "").unwrap();
        let id = begun["id"].as_str().unwrap();
        self.tell.borrow_mut().append(id, &[2500; 8000]).unwrap();
        self.local(json!({"op":"seal","id":id,"interrupted":false}), "")
            .unwrap();
        self.local(json!({"op":"decode","id":id,"clean":true}), says)
            .unwrap()
    }

    /// Records a meeting and stops it. Complete only after `transcribe`.
    fn meet(&self, profile: &str, local_only: bool, title: &str) -> String {
        let start = json!({"op":"meetingStart","title":title,"consent":"verbal",
            "privacy_profile":profile,"local_only":local_only});
        let id = self.local(start, "").unwrap()["id"].clone();
        let id = id.as_str().unwrap().to_owned();
        self.tell.borrow_mut().append(&id, &[2500; 8000]).unwrap();
        self.local(json!({"op":"meetingStop","id":id}), "").unwrap();
        id
    }

    fn transcribe(&self, id: &str, says: &str) {
        self.local(json!({"op":"meetingTranscribe","id":id}), says)
            .unwrap();
    }

    /// Writes `private` into the metadata of a stored dictation.
    fn mark(&self, id: &Value, private: Value) {
        let file = format!("recordings/{}.meta.json", id.as_str().unwrap());
        let meta = json!({"model":"parakeet","private":private});
        fs::write(self.home().join(file), meta.to_string()).unwrap();
    }

    fn deliver(&self) -> Value {
        self.sync(json!({"op":"syncDeliver"}))
    }

    fn agent(&self, dictations: bool, meetings: bool) {
        if self.sync(json!({"op":"syncAgent"}))["set"] == false {
            self.sync(json!({"op":"syncAgentSave","url":AGENT}));
        }
        self.sync(json!({"op":"syncAgentSet","dictations":dictations,"meetings":meetings}));
    }

    fn share(&self, dictations: bool) {
        self.sync(json!({"op":"syncOptions","dictations":dictations}));
    }

    fn outbox(&self) -> PathBuf {
        self.home().join("data/sync/outbox.json")
    }

    fn queue(&self) -> Vec<Value> {
        let bytes = fs::read(self.outbox()).unwrap_or(b"[]".to_vec());
        serde_json::from_slice(&bytes).unwrap()
    }

    /// Lets the wait before the next retry pass.
    fn hurry(&self) {
        self.hurry_with(u64::MAX);
    }

    /// The same, with at most `attempts` failures on record.
    fn hurry_with(&self, attempts: u64) {
        let mut all = self.queue();
        for d in &mut all {
            d["due"] = json!(0);
            d["attempts"] = json!(d["attempts"].as_u64().unwrap().min(attempts));
        }
        if !all.is_empty() {
            fs::write(self.outbox(), json!(all).to_string()).unwrap();
        }
    }

    fn uri(&self) -> String {
        let qr = self.sync(json!({"op":"syncQr"}));
        qr["uri"].as_str().unwrap().into()
    }

    fn vault(&self, lane: &str) -> SyncKey {
        side(&self.uri(), lane)
    }

    /// What another device reads from the dictation vault.
    fn shared_dictations(&self) -> Vec<Value> {
        let bundles = self.world.open(&self.vault("dictations-v1"));
        bundles.iter().map(dictation).collect()
    }
}

/// The checks `DictationSync.decode` makes on a Mac.
fn dictation(bundle: &Value) -> Value {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let [record] = bundle["records"].as_array().unwrap().as_slice() else {
        panic!("one record per bundle")
    };
    assert!(bundle.get("snapshot").is_none());
    let id = &bundle["id"];
    assert_eq!(id.as_str().unwrap(), id.as_str().unwrap().to_uppercase());
    assert_eq!(record["key"], json!({"kind":"dictation","id":id}));
    assert_eq!(record["version"], json!({"counter":1,"device":"android"}));
    assert_eq!((&record["op"], &bundle["device"]), (id, &json!("android")));
    let payload = STANDARD
        .decode(record["payload"].as_str().unwrap())
        .unwrap();
    let value: Value = serde_json::from_slice(&payload).unwrap();
    assert_eq!(value.as_object().unwrap().len(), 4);
    assert_eq!(
        (&value["id"], &value["sourceDevice"]),
        (id, &json!("android"))
    );
    assert!(value["createdAt"].as_f64().unwrap() > 1.7e9);
    value
}

/// What the test expects of one recording. `None` means it never queued.
struct Thing {
    mark: String,
    meeting: bool,
    vault: bool,
    agent: bool,
}

#[derive(Default)]
struct Model {
    incognito: bool,
    share: bool,
    dictations: bool,
    meetings: bool,
    things: Vec<Thing>,
    /// Read up front, because the session is locked during a transfer.
    vault: Option<SyncKey>,
}

impl Model {
    /// A switch that goes off drops what waited for it.
    fn settle(&mut self) {
        for t in &mut self.things {
            t.vault &= self.share;
            t.agent &= if t.meeting {
                self.meetings
            } else {
                self.dictations
            };
        }
    }

    fn add(&mut self, mark: &str, meeting: bool, may_leave: bool) {
        let open = may_leave && !self.incognito;
        self.things.push(Thing {
            mark: mark.into(),
            meeting,
            vault: open && !meeting && self.share,
            agent: open
                && if meeting {
                    self.meetings
                } else {
                    self.dictations
                },
        });
    }

    fn find(&mut self, text: &str) -> &mut Thing {
        let mut found = self.things.iter_mut().filter(|t| text.contains(&t.mark));
        let thing = found.next().unwrap_or_else(|| panic!("unknown: {text}"));
        assert!(found.next().is_none());
        thing
    }
}

/// One change of a lock or switch, on the phone and in the model.
fn flip(phone: &Phone, model: &RefCell<Model>, choice: usize) {
    let mut m = model.borrow_mut();
    match choice {
        // Incognito ends more often than it starts, or little is left to send.
        0 | 1 => m.incognito = choice == 0 && !m.incognito,
        2 => m.share = !m.share,
        3 => m.dictations = !m.dictations,
        _ => m.meetings = !m.meetings,
    }
    match choice {
        0 | 1 => phone.incognito(m.incognito),
        2 => phone.share(m.share),
        _ => phone.agent(m.dictations, m.meetings),
    }
    m.settle();
}

/// Every transmitted body against the model, at the state it was sent in.
fn check(phone: &Phone, model: &RefCell<Model>, answered: bool) {
    let mut m = model.borrow_mut();
    let key = m.vault.take().unwrap();
    for (vault, blob) in phone.world.uploads.borrow_mut().drain(..) {
        assert_eq!(vault, key.vault_id());
        let bundle = SyncEnvelope::open_payload(&blob, &key).unwrap();
        let d = dictation(&serde_json::from_slice(&bundle).unwrap());
        assert!(!m.incognito, "sent to the vault in incognito");
        let thing = m.find(d["text"].as_str().unwrap());
        assert!(thing.vault, "{} must not reach the vault", thing.mark);
        thing.vault = false;
    }
    m.vault = Some(key);
    for post in phone.world.posts.borrow_mut().drain(..) {
        assert!(!m.incognito, "posted in incognito");
        let body = post.json();
        let thing = m.find(&body["data"].to_string());
        assert!(thing.agent, "{} must not reach the agent", thing.mark);
        assert_eq!(thing.meeting, body["data"]["resource"] == "meeting");
        if answered && body["event"] != "meeting.completed" {
            thing.agent = false;
        }
    }
}

#[test]
fn every_lock_holds_before_queueing_before_sending_and_before_every_retry() {
    let mut sent = 0;
    for seed in 1..=12 {
        let mut dice = Dice(seed * 0x9e37_79b9);
        let phone = Phone::paired();
        let model = Rc::new(RefCell::new(Model {
            vault: Some(phone.vault("dictations-v1")),
            ..Model::default()
        }));
        for choice in [2, 3, 4] {
            flip(&phone, &model, choice);
        }
        for step in 0..70 {
            let mark = format!("Marke{}Q", step + 100);
            match dice.below(12) {
                0..=2 => {
                    let word = ["Termin", "Kunde", "POINT", "Einkauf"][dice.below(4)];
                    let open = !matches!(word, "Kunde" | "POINT");
                    let reply = phone.dictate(&format!("{word} {mark}"));
                    let private = model.borrow().incognito;
                    assert_eq!(reply.get("private"), private.then_some(&json!(true)));
                    model.borrow_mut().add(&mark, false, open);
                    if !private && dice.below(5) == 0 {
                        phone.mark(&reply["id"], json!(true));
                        let mut m = model.borrow_mut();
                        let thing = m.find(&mark);
                        (thing.vault, thing.agent) = (false, false);
                    }
                }
                3 | 4 => {
                    let profile = ["Privat", "GenAI", "Lokal", "POINT", "Kunde"][dice.below(5)];
                    let only = dice.below(4) == 0;
                    let id = phone.meet(profile, only, &mark);
                    if dice.below(4) == 0 {
                        // Never transcribed, so it stays unfinished.
                        continue;
                    }
                    phone.transcribe(&id, "Gesagt.");
                    let open = matches!(profile, "Privat" | "GenAI") && !only;
                    model.borrow_mut().add(&mark, true, open);
                    if open && dice.below(3) == 0 {
                        // The independent lock file appears afterwards.
                        let lock = format!("data/meetings/{id}.local");
                        fs::write(phone.home().join(lock), []).unwrap();
                        model.borrow_mut().find(&mark).agent = false;
                    }
                }
                5..=7 => flip(&phone, &model, dice.below(5)),
                _ => {
                    let fails = dice.below(3) == 0;
                    if fails {
                        let answer = [Ok(500), Ok(302), Err("network")][dice.below(3)];
                        phone.world.answers.borrow_mut().push_back(answer);
                    }
                    if dice.below(2) == 0 {
                        let (p, m) = (phone.clone(), model.clone());
                        // Off and on again: what waited stays dropped.
                        let back = dice.below(3) == 0;
                        let choice = if back {
                            2 + dice.below(3)
                        } else {
                            dice.below(5)
                        };
                        let hook: Hook = Box::new(move || {
                            // What went out before this moment was allowed then.
                            check(&p, &m, !fails);
                            flip(&p, &m, choice);
                            if back {
                                flip(&p, &m, choice);
                            }
                        });
                        let moment = dice.below(2) == 0;
                        let slot = if moment {
                            &phone.world.during_lookup
                        } else {
                            &phone.world.during_connect
                        };
                        *slot.borrow_mut() = Some(hook);
                    }
                    // Giving up after five tries has its own test.
                    phone.hurry_with(3);
                    let before = phone.world.traffic();
                    let quiet = model.borrow().incognito;
                    sent += phone.deliver()["sent"].as_u64().unwrap();
                    if quiet {
                        assert_eq!(phone.world.traffic(), before, "traffic in incognito");
                    }
                    check(&phone, &model, !fails);
                    phone.world.answers.borrow_mut().clear();
                    phone.world.during_lookup.borrow_mut().take();
                    phone.world.during_connect.borrow_mut().take();
                }
            }
            let queue = json!(phone.queue()).to_string();
            assert!(!queue.contains("Marke"), "the queue holds references only");
        }
        // The other direction: everything that was allowed arrives.
        if model.borrow().incognito {
            flip(&phone, &model, 1);
        }
        phone.hurry_with(3);
        sent += phone.deliver()["sent"].as_u64().unwrap();
        check(&phone, &model, true);
        for thing in &model.borrow().things {
            assert!(!thing.vault && !thing.agent, "{} was lost", thing.mark);
        }
        assert!(phone.queue().is_empty());
    }
    assert!(sent > 40, "only {sent} deliveries: the model tests nothing");
}

#[test]
fn a_lock_set_while_a_delivery_waits_means_no_traffic_and_no_loss_of_order() {
    type Lock = fn(&Phone, &str);
    let locks: [(&str, bool, Lock); 5] = [
        ("incognito", true, |p, _| p.incognito(true)),
        ("switches off", false, |p, _| {
            p.share(false);
            p.agent(false, false);
        }),
        ("disconnected", false, |p, _| {
            p.sync(json!({"op":"syncDisconnect"}));
            p.sync(json!({"op":"syncAgentRemove"}));
        }),
        ("text deleted", false, |p, id| {
            fs::remove_file(p.home().join(format!("recordings/{id}.txt"))).unwrap()
        }),
        ("damaged settings", true, |p, _| {
            fs::write(p.home().join("data/dictation.json"), "{").unwrap()
        }),
    ];
    for (name, kept, lock) in locks {
        // Before the first try, and before a retry.
        for tried in [false, true] {
            let phone = Phone::paired();
            phone.share(true);
            phone.agent(true, false);
            let id = phone.dictate("Milch kaufen")["id"].clone();
            assert_eq!(phone.queue().len(), 2);
            if tried {
                phone.world.answers.borrow_mut().push_back(Err("network"));
                *phone.world.broken.borrow_mut() = Some("PUT".into());
                assert_eq!(phone.deliver()["sent"], 0);
                *phone.world.broken.borrow_mut() = None;
                assert!(phone.queue().iter().all(|d| d["attempts"] == 1));
                phone.hurry();
            }
            lock(&phone, id.as_str().unwrap());
            let before = phone.world.traffic();
            let reply = phone.deliver();
            assert_eq!(reply, json!({"sent":0,"next":null}), "{name}");
            assert_eq!(phone.world.traffic(), before, "{name}");
            assert_eq!(phone.queue().len(), if kept { 2 } else { 0 }, "{name}");
            if name == "incognito" {
                phone.incognito(false);
                assert_eq!(phone.deliver()["sent"], 2);
                assert_eq!(phone.shared_dictations().len(), 1);
            }
        }
    }
}

#[test]
fn a_meeting_that_is_no_finished_standard_meeting_any_more_stays_home() {
    let locks = [
        ("status", json!("stopped")),
        ("status", json!("paused")),
        ("privacy_profile", json!("point")),
        ("privacy_profile", json!("kunde")),
        ("privacy_profile", json!("lokal")),
        ("local_only", json!(true)),
        ("consent", Value::Null),
        ("segments", json!([])),
        ("lock file", Value::Null),
        ("deleted", Value::Null),
    ];
    for (field, value) in locks {
        for tried in [false, true] {
            let phone = Phone::paired();
            phone.agent(false, true);
            let id = phone.meet("Privat", false, "Plan");
            phone.transcribe(&id, "Wir fangen an.");
            assert_eq!(phone.queue().len(), 2);
            if tried {
                phone.world.answers.borrow_mut().push_back(Ok(500));
                assert_eq!(phone.deliver()["sent"], 0);
                phone.hurry();
            }
            let file = |kind| phone.home().join(format!("data/meetings/{id}.{kind}"));
            match field {
                "lock file" => fs::write(file("local"), []).unwrap(),
                "deleted" => {
                    let delete = json!({"op":"meetingDelete","id":id});
                    phone.local(delete, "").unwrap();
                }
                field => {
                    let bytes = fs::read(file("json")).unwrap();
                    let mut meeting: Value = serde_json::from_slice(&bytes).unwrap();
                    assert!(meeting.get(field).is_some(), "{field}");
                    meeting[field] = value.clone();
                    fs::write(file("json"), meeting.to_string()).unwrap();
                }
            }
            if field != "deleted" {
                // Still a valid meeting. Only sharing it is over.
                phone
                    .local(json!({"op":"meetingDetail","id":id}), "")
                    .unwrap();
            }
            let before = phone.world.traffic();
            assert_eq!(phone.deliver(), json!({"sent":0,"next":null}));
            assert_eq!(phone.world.traffic(), before, "{field} {value}");
            assert!(phone.queue().is_empty());
        }
    }
}

#[test]
fn a_lock_set_while_connecting_stops_the_body() {
    for agent in [true, false] {
        let phone = Phone::paired();
        if agent {
            phone.agent(true, true);
        } else {
            phone.share(true);
        }
        phone.dictate("Milch kaufen");
        let p = phone.clone();
        *phone.world.during_connect.borrow_mut() = Some(Box::new(move || p.incognito(true)));
        assert_eq!(phone.deliver()["sent"], 0);
        assert!(phone.world.posts.borrow().is_empty());
        assert!(phone.world.uploads.borrow().is_empty());
        assert_eq!(phone.queue()[0]["attempts"], 0, "a pause is no failure");
        phone.incognito(false);
        assert_eq!(phone.deliver()["sent"], 1);
    }
}

#[test]
fn a_dictation_marked_private_reaches_neither_the_vault_nor_the_agent() {
    for when in ["waiting", "tried", "lookup", "connecting"] {
        for agent in [true, false] {
            let phone = Phone::paired();
            if agent {
                phone.agent(true, false);
            } else {
                phone.share(true);
            }
            let id = phone.dictate("Milch kaufen")["id"].clone();
            assert_eq!(phone.queue().len(), 1);
            if when == "tried" {
                phone.world.answers.borrow_mut().push_back(Err("network"));
                *phone.world.broken.borrow_mut() = Some("PUT".into());
                assert_eq!(phone.deliver()["sent"], 0);
                *phone.world.broken.borrow_mut() = None;
                phone.world.posts.borrow_mut().clear();
                phone.world.uploads.borrow_mut().clear();
                phone.hurry();
            }
            let p = phone.clone();
            let lock: Hook = Box::new(move || p.mark(&id, json!(true)));
            match when {
                "lookup" if agent => *phone.world.during_lookup.borrow_mut() = Some(lock),
                "lookup" | "connecting" => *phone.world.during_connect.borrow_mut() = Some(lock),
                _ => lock(),
            }
            let before = phone.world.traffic();
            assert_eq!(phone.deliver()["sent"], 0, "{when}");
            if matches!(when, "waiting" | "tried") {
                assert_eq!(phone.world.traffic(), before, "{when}");
            }
            assert!(phone.world.posts.borrow().is_empty(), "{when}");
            assert!(phone.world.uploads.borrow().is_empty(), "{when}");
            phone.hurry();
            assert_eq!(phone.deliver(), json!({"sent":0,"next":null}));
            assert!(phone.queue().is_empty(), "{when}");
        }
    }
}

#[test]
fn only_metadata_that_clearly_says_not_private_lets_a_dictation_out() {
    let whole = |private: &str| format!(r#"{{"model":"parakeet","private":{private}}}"#);
    for (meta, sent) in [
        (whole("false"), 2),
        (whole("null"), 2),
        (r#"{"model":"parakeet"}"#.into(), 2),
        (whole("true"), 0),
        (whole("1"), 0),
        (whole(r#""false""#), 0),
        (r#"{"private":fal"#.into(), 0),
        ("[]".into(), 0),
        (String::new(), 0),
    ] {
        let phone = Phone::paired();
        phone.share(true);
        phone.agent(true, false);
        let id = phone.dictate("Milch kaufen")["id"].clone();
        let file = format!("recordings/{}.meta.json", id.as_str().unwrap());
        fs::write(phone.home().join(file), &meta).unwrap();
        assert_eq!(phone.deliver()["sent"], sent, "{meta}");
        let left = phone.world.posts.borrow().len() + phone.world.uploads.borrow().len();
        assert_eq!(left, sent, "{meta}");
    }
}

#[test]
fn switching_off_and_on_again_does_not_revive_a_copy_in_flight() {
    for agent in [true, false] {
        for lookup in [true, false] {
            let phone = Phone::paired();
            let switch = move |p: &Phone, on| if agent { p.agent(on, on) } else { p.share(on) };
            switch(&phone, true);
            phone.dictate("Milch kaufen");
            let p = phone.clone();
            let hook: Hook = Box::new(move || {
                switch(&p, false);
                switch(&p, true);
            });
            // The relay is no name the user entered, so it has no lookup.
            let slot = if lookup && agent {
                &phone.world.during_lookup
            } else {
                &phone.world.during_connect
            };
            *slot.borrow_mut() = Some(hook);
            assert_eq!(phone.deliver()["sent"], 0);
            assert!(phone.world.posts.borrow().is_empty());
            assert!(phone.world.uploads.borrow().is_empty());
            assert!(phone.queue().is_empty(), "it was dropped, not postponed");
            // The switch is on, so the next one leaves.
            phone.dictate("Brot kaufen");
            assert_eq!(phone.deliver()["sent"], 1);
        }
    }
}

#[test]
fn a_text_corrected_while_connecting_leaves_only_in_its_new_form() {
    for agent in [true, false] {
        let phone = Phone::paired();
        phone.share(!agent);
        phone.agent(agent, false);
        let id = phone.dictate("Milch kaufen")["id"].clone();
        let p = phone.clone();
        *phone.world.during_connect.borrow_mut() = Some(Box::new(move || {
            let fix = json!({"op":"correct","id":id,"offset":0,"original":"Milch",
                "replacement":"Hafermilch"});
            p.local(fix, "").unwrap();
        }));
        assert_eq!(phone.deliver()["sent"], 0);
        assert!(phone.world.posts.borrow().is_empty() && phone.world.uploads.borrow().is_empty());
        assert_eq!(phone.deliver()["sent"], 1);
        let text = if agent {
            phone.world.posts.borrow()[0].json()["data"]["text"].clone()
        } else {
            phone.shared_dictations()[0]["text"].clone()
        };
        assert_eq!(text, "Hafermilch kaufen");
    }
}

#[test]
fn the_connection_goes_to_the_address_that_was_checked() {
    let public: IpAddr = [93, 184, 215, 14].into();
    let home: IpAddr = [192, 168, 1, 4].into();
    let phone = Phone::paired();
    phone.agent(true, false);
    phone.dictate("Milch kaufen");
    // The name turns to the home network right after it was checked. The
    // permit is asked in between, so the change comes with the first question.
    let world = Rc::downgrade(&phone.world);
    let rebind = move || {
        let world = world.upgrade().unwrap();
        *world.rebind.borrow_mut() = Some(home);
    };
    *phone.world.during_lookup.borrow_mut() = Some(Box::new(rebind));
    assert_eq!(phone.deliver()["sent"], 1);
    assert_eq!(
        *phone.world.resolved.borrow(),
        [home],
        "the name has changed"
    );
    assert_eq!(*phone.world.reached.borrow(), [public]);
    assert_eq!(phone.world.lookups.get(), 1, "one lookup per attempt");

    // From now on the lookup itself says so, and nothing connects.
    phone.dictate("Brot kaufen");
    phone.hurry();
    assert_eq!(phone.deliver()["sent"], 0);
    assert_eq!(phone.world.connected.get(), 1);
    assert_eq!(phone.world.posts.borrow().len(), 1);
    let error = phone.sync(json!({"op":"syncAgent"}))["last"]["error"].clone();
    assert_eq!(error, "private");
}

#[test]
fn nothing_is_sent_by_default_and_old_dictations_stay_home() {
    let phone = Phone::paired();
    phone.dictate("Vor dem Einschalten");
    let id = phone.meet("Privat", false, "Plan");
    phone.transcribe(&id, "Gesagt.");
    let before = phone.world.traffic();
    assert_eq!(phone.deliver(), json!({"sent":0,"next":null}));
    assert_eq!(phone.world.traffic(), before);
    assert!(!phone.outbox().exists());
    let status = phone.sync(json!({"op":"syncStatus"}));
    assert_eq!(
        (&status["dictations"], &status["profiles"]),
        (&json!(false), &json!(false))
    );
    phone.sync(json!({"op":"syncRun"}));
    let main = pairing(&phone.uri()).key.vault_id();
    for line in phone.world.relay.borrow().iter() {
        assert!(
            line.ends_with(&main),
            "a side vault without its switch: {line}"
        );
    }
    phone.share(true);
    phone.agent(true, true);
    phone.sync(json!({"op":"syncRun"}));
    assert_eq!(phone.deliver()["sent"], 0);
    assert!(phone.shared_dictations().is_empty());
}

#[test]
fn an_android_dictation_arrives_as_the_mac_reads_it() {
    let phone = Phone::paired();
    phone.share(true);
    phone.dictate("Milch und Brot kaufen");
    let status = phone.sync(json!({"op":"syncStatus"}));
    assert_eq!(
        (&status["waiting"], &status["paused"]),
        (&json!(1), &json!(false))
    );
    // A lost reply must not turn into a second copy.
    *phone.world.broken.borrow_mut() = Some("PUT".into());
    assert_eq!(phone.deliver()["sent"], 0);
    *phone.world.broken.borrow_mut() = None;
    let ran = phone.sync(json!({"op":"syncRun"}));
    assert_eq!(ran, json!({"uploaded":1,"downloaded":0}));
    let all = phone.shared_dictations();
    assert_eq!(all.len(), 1);
    assert_eq!(all[0]["text"], "Milch und Brot kaufen");
    assert_eq!(all[0]["sourceDevice"], "android");
    // The main vault never carries a dictation.
    let main = pairing(&phone.uri()).key;
    assert!(!json!(phone.world.open(&main))
        .to_string()
        .contains("\"dictation\""));
    let status = phone.sync(json!({"op":"syncStatus"}));
    assert_eq!(
        (&status["waiting"], &status["last"]["uploaded"]),
        (&json!(0), &json!(1))
    );
}

#[test]
fn a_corrected_text_is_a_new_event_and_a_retry_repeats_its_bytes() {
    let phone = Phone::paired();
    phone.agent(true, false);
    let id = phone.dictate("Milch kaufen")["id"].clone();
    for _ in 0..2 {
        phone.world.answers.borrow_mut().push_back(Ok(503));
        phone.hurry();
        phone.deliver();
    }
    let fix =
        json!({"op":"correct","id":id,"offset":0,"original":"Milch","replacement":"Hafermilch"});
    phone.local(fix, "").unwrap();
    phone.hurry();
    assert_eq!(phone.deliver()["sent"], 1);
    let posts = phone.world.posts.borrow();
    assert_eq!(posts[0].body, posts[1].body);
    let delivery = |i: usize| posts[i].headers["X-Tell-Delivery"].clone();
    assert_eq!(delivery(0), delivery(1));
    assert_ne!(delivery(1), delivery(2));
    assert_eq!(posts[2].json()["data"]["text"], "Hafermilch kaufen");
}

#[test]
fn only_https_to_public_addresses_and_every_post_is_signed() {
    let phone = Phone::paired();
    for (url, code) in [
        ("http://agent.example.org/tell", "https"),
        ("http://127.0.0.1:8080/", "https"),
        ("http://localhost/", "https"),
        ("ftp://agent.example.org/", "https"),
        ("https://localhost/", "private"),
        ("https://127.0.0.1/", "private"),
        ("https://192.168.1.4/", "private"),
        ("https://10.0.0.1/", "private"),
        ("https://172.20.0.1/", "private"),
        ("https://100.99.1.2/", "private"),
        ("https://169.254.169.254/", "private"),
        ("https://[::1]/", "private"),
        ("https://[fd12::1]/", "private"),
        ("https://[::ffff:192.168.1.4]/", "private"),
        ("https://user:pass@agent.example.org/", "address"),
        ("agent.example.org", "address"),
        ("", "address"),
    ] {
        let save = json!({"op":"syncAgentSave","url":url});
        assert_eq!(phone.try_sync(save), Err(code), "{url}");
    }
    assert_eq!(phone.sync(json!({"op":"syncAgent"})), json!({"set":false}));

    phone.agent(true, true);
    let secret = phone.sync(json!({"op":"syncAgentSecret"}))["secret"].clone();
    let secret = secret.as_str().unwrap();
    assert_eq!(secret.len(), "whsec_".len() + 64);
    let file = fs::read_to_string(phone.home().join("data/webhook.json")).unwrap();
    assert!(!file.contains(secret) && !file.contains("whsec_"));

    phone.dictate("Milch kaufen");
    // One private answer spoils the name, whatever else it resolves to.
    for ip in [
        "192.168.1.4",
        "127.0.0.1",
        "::1",
        "fd12::1",
        "64:ff9b::a00:1",
        "::ffff:10.0.0.1",
        "169.254.169.254",
        "100.64.0.1",
        "224.0.0.1",
        "ff02::1",
        "fe80::1",
        "0.0.0.0",
    ] {
        phone.world.resolved.borrow_mut().push(ip.parse().unwrap());
        phone.hurry();
        phone.deliver();
        phone.world.resolved.borrow_mut().pop();
        assert_eq!(phone.world.connected.get(), 0, "{ip}");
        let mut queue = phone.queue();
        queue[0]["attempts"] = json!(0);
        fs::write(phone.outbox(), json!(queue).to_string()).unwrap();
    }
    let error = phone.sync(json!({"op":"syncAgent"}))["last"]["error"].clone();
    assert_eq!(error, "private");

    phone
        .world
        .resolved
        .borrow_mut()
        .push("64:ff9b::5db8:d70e".parse().unwrap());
    let id = phone.meet("Privat", false, "Plan");
    phone.transcribe(&id, "Wir fangen an.");
    phone.hurry();
    assert_eq!(phone.deliver()["sent"], 3);
    let test = phone.sync(json!({"op":"syncAgentTest"}));
    assert_eq!(test, json!({"ok":true,"status":204}));
    let posts = phone.world.posts.borrow();
    let events: Vec<_> = posts.iter().map(|p| p.json()["event"].clone()).collect();
    let expected = [
        "dictation.created",
        "meeting.completed",
        "transcript.ready",
        "webhook.test",
    ];
    assert_eq!(events, expected);
    for post in posts.iter() {
        let (h, body) = (&post.headers, post.json());
        assert_eq!(post.url, AGENT);
        let time = h["X-Tell-Timestamp"].parse().unwrap();
        let expected = signature(secret.as_bytes(), time, &post.body);
        assert_eq!(h["X-Tell-Signature-256"], expected);
        assert_eq!(h["X-Tell-Event"], body["event"]);
        assert_eq!(h["X-Tell-Delivery"], body["event_id"]);
        assert_eq!(h["User-Agent"], "Tell-Webhooks/1");
        assert_eq!(h["Content-Type"], "application/json; charset=utf-8");
        assert_eq!(body["schema"], "tell.event.v1");
        assert_eq!(body["source_device"], "android");
    }
    assert_eq!(
        posts[0].json()["data"],
        json!({"resource":"dictation","text":"Milch kaufen"})
    );
    assert_eq!(posts[1].json()["data"]["segment_count"], 1);
    assert_eq!(posts[2].json()["resource_id"], json!(id));
    assert_eq!(
        posts[2].json()["data"]["segments"][0]["text"],
        "Wir fangen an."
    );
    assert_eq!(posts[3].json()["data"], json!({"resource":"test"}));
    assert_eq!(posts[3].json()["payload_mode"], "id_only");
}

#[test]
fn an_agent_that_keeps_failing_gets_five_tries_and_a_new_address_starts_empty() {
    let phone = Phone::paired();
    phone.agent(true, false);
    phone.dictate("Milch kaufen");
    for attempt in 1..=5 {
        phone.world.answers.borrow_mut().push_back(Ok(302));
        phone.hurry();
        let next = phone.deliver()["next"].as_f64();
        let wait = [1., 5., 30., 120.].get(attempt - 1).copied();
        assert_eq!(next.map(f64::ceil), wait, "after attempt {attempt}");
    }
    assert!(phone.queue().is_empty());
    let status = phone.sync(json!({"op":"syncAgent"}));
    assert_eq!(status["last"]["status"], 302);

    phone.dictate("Brot kaufen");
    let old = phone.sync(json!({"op":"syncAgentSecret"}));
    let saved = phone.sync(json!({"op":"syncAgentSave","url":"https://new.example.org/"}));
    assert_eq!(
        (&saved["dictations"], &saved["meetings"]),
        (&json!(false), &json!(false))
    );
    assert_eq!(
        (&saved["waiting"], &saved["last"]),
        (&json!(0), &Value::Null)
    );
    assert_ne!(phone.sync(json!({"op":"syncAgentSecret"})), old);
    phone.incognito(true);
    let test = phone.try_sync(json!({"op":"syncAgentTest"}));
    assert_eq!(test, Err("withheld"));
    assert_eq!(phone.world.connected.get(), 5);
}

const PROFILE: &str = "0B5E7C1A-1111-4222-8333-444455556666";

fn change(revision: u64, operation: u8, name: Option<&str>) -> Value {
    let mut change = json!({"id":PROFILE,"revision":revision,
        "operation":format!("{operation:02X}000000-0000-4000-8000-000000000000")});
    if let Some(name) = name {
        // Every field `DictationProfile` requires, and one of a later version.
        change["profile"] = json!({"id":PROFILE,"name":name,"sttEngine":"parakeet",
            "language":"de","vocabularySet":[],"fillersOff":false,"formatting":true,
            "selfCorrection":false,"bundleIDs":["com.apple.mail"],"domains":[],
            "hotkey":3,"delivery":"clipboardOnly","onlyOnMac":7});
    }
    change
}

fn names(phone: &Phone) -> Vec<String> {
    let state = phone.local(json!({"op":"dictation"}), "").unwrap();
    let all = state["profiles"].as_array().unwrap().iter();
    all.map(|p| p["name"].as_str().unwrap().into()).collect()
}

/// The order `ProfileStore.Change.wins` defines, written a second time.
fn wins(a: &Value, b: &Value) -> bool {
    let (ra, rb) = (
        a["revision"].as_u64().unwrap(),
        b["revision"].as_u64().unwrap(),
    );
    let (da, db) = (a.get("profile").is_none(), b.get("profile").is_none());
    if ra != rb {
        ra > rb
    } else if da != db {
        da
    } else {
        a["operation"].as_str().unwrap() > b["operation"].as_str().unwrap()
    }
}

#[test]
fn profiles_converge_on_the_highest_revision_in_any_order() {
    let top = u64::MAX - 1;
    let pool = [
        change(1, 0xF0, Some("alt")),
        change(2, 0x10, Some("neu")),
        change(2, 0x20, Some("neuer")),
        change(2, 0x05, None),
        change(3, 0x01, Some("wieder da")),
        change(3, 0x02, Some("zuletzt")),
        change(top, 0x01, Some("ganz oben")),
    ];
    for seed in 1..=8 {
        let mut dice = Dice(seed * 0x51_7cc1);
        let phone = Phone::paired();
        phone.sync(json!({"op":"syncOptions","profiles":true}));
        let key = phone.vault("profiles-v1");
        let mut best: Option<Value> = None;
        for _ in 0..7 {
            let next = pool[dice.below(if seed % 2 == 0 { 7 } else { 6 })].clone();
            phone.world.put(&key, next.to_string().as_bytes());
            phone.sync(json!({"op":"syncRun"}));
            if best.as_ref().is_none_or(|b| wins(&next, b)) {
                best = Some(next);
            }
            let name = best.as_ref().unwrap()["profile"]["name"].as_str();
            assert_eq!(names(&phone), Vec::from_iter(name));
        }
        // Received changes are never echoed, and fields of other devices stay.
        assert_eq!(phone.world.open(&key).len(), 7);
        let bytes = fs::read(phone.home().join("data/profiles.json")).unwrap();
        let stored: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(stored, json!([best]));
    }
}

#[test]
fn profiles_travel_between_phones_in_their_own_vault() {
    let first = Phone::paired();
    let second = Phone::new(&first.world);
    let uri = first.uri();
    second.sync(json!({"op":"syncPair","uri":uri}));
    for phone in [&first, &second] {
        phone.sync(json!({"op":"syncOptions","profiles":true}));
    }
    let run = |phone: &Phone| phone.sync(json!({"op":"syncRun"}));
    let save = |phone: &Phone, id: Value, name: &str| {
        let save = json!({"op":"saveProfile","id":id,"name":name,"fillersOff":true,
            "formatting":true,"selfCorrection":true,"vocabulary":["Eisvogel"]});
        phone.local(save, "").unwrap()["id"].clone()
    };
    let id = save(&first, Value::Null, "Mail");
    assert_eq!(run(&first), json!({"uploaded":1,"downloaded":0}));
    assert_eq!(run(&second), json!({"uploaded":0,"downloaded":1}));
    assert_eq!(names(&second), ["Mail"]);
    // Both edit. The deletion has the lower revision and loses.
    save(&second, id.clone(), "Mail 2");
    save(&second, id.clone(), "Mail 3");
    let remove = json!({"op":"removeProfile","id":id});
    first.local(remove, "").unwrap();
    for phone in [&first, &second, &first, &second] {
        run(phone);
    }
    assert_eq!(names(&first), ["Mail 3"]);
    assert_eq!(names(&second), ["Mail 3"]);
    assert_eq!(run(&first), json!({"uploaded":0,"downloaded":0}));

    let key = side(&uri, "profiles-v1");
    let main = pairing(&uri).key;
    assert_ne!(key.vault_id(), main.vault_id());
    assert!(
        first.world.open(&main).is_empty(),
        "no profile in the main vault"
    );
    assert_eq!(first.world.open(&key).len(), 3);
    let receipts = first
        .home()
        .join(format!("data/sync/profiles/{}", key.vault_id()));
    let scope = fs::read_dir(receipts)
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path();
    let files: Vec<_> = fs::read_dir(scope).unwrap().map(|f| f.unwrap()).collect();
    let receipts = files.iter().filter(|f| f.file_name() != "cursor");
    let sizes: Vec<_> = receipts.map(|f| f.metadata().unwrap().len()).collect();
    assert_eq!(sizes, [0, 0, 0]);
}

#[test]
fn damaged_and_oversized_profile_changes_are_skipped() {
    let phone = Phone::paired();
    phone.sync(json!({"op":"syncOptions","profiles":true}));
    let key = phone.vault("profiles-v1");
    let mut other = change(9, 1, Some("fremd"));
    other["profile"]["id"] = json!(PROFILE.replace('0', "1"));
    let long = "x".repeat(64_000);
    let mut path = change(9, 1, Some("Pfad"));
    path["operation"] = json!("../../../../../../../../../../../../x");
    for bad in [
        change(0, 1, Some("null")),
        change(u64::MAX, 1, Some("zu hoch")),
        change(9, 1, Some("  ")),
        change(9, 1, Some(&long)),
        other,
        path,
        json!({"id":PROFILE}),
    ] {
        phone.world.put(&key, bad.to_string().as_bytes());
    }
    // Sealed for another vault.
    phone.world.put(&side(&phone.uri(), LANES[0]), b"{}");
    phone
        .world
        .put(&key, change(1, 1, Some("gut")).to_string().as_bytes());
    let ran = phone.sync(json!({"op":"syncRun"}));
    assert_eq!(ran, json!({"uploaded":0,"downloaded":1}));
    assert_eq!(names(&phone), ["gut"]);
}

#[test]
fn a_profile_the_mac_could_not_read_never_replaces_a_valid_one() {
    let required = [
        "id",
        "name",
        "sttEngine",
        "language",
        "vocabularySet",
        "fillersOff",
        "formatting",
        "bundleIDs",
        "domains",
        "delivery",
    ];
    let set = |field: &str, value: Value| {
        let mut change = change(2, 2, Some("kaputt"));
        change["profile"][field] = value;
        change
    };
    let mut bad: Vec<_> = required
        .iter()
        .map(|field| {
            let mut change = change(2, 2, Some("kaputt"));
            let profile = change["profile"].as_object_mut().unwrap();
            assert!(profile.remove(*field).is_some());
            change
        })
        .collect();
    bad.extend(required.iter().map(|field| set(field, Value::Null)));
    bad.extend([
        set("sttEngine", json!("whisper")),
        set("sttEngine", json!("Parakeet")),
        set("sttEngine", json!({"parakeet":null})),
        set("delivery", json!("paste")),
        set("delivery", json!("")),
        set("hotkey", json!("3")),
        set("bundleIDs", json!([7])),
        set("domains", json!("example.org")),
        set("fillersOff", json!(1)),
    ]);
    let phone = Phone::paired();
    phone.sync(json!({"op":"syncOptions","profiles":true}));
    let key = phone.vault("profiles-v1");
    let run = || phone.sync(json!({"op":"syncRun"}))["downloaded"].clone();
    phone
        .world
        .put(&key, change(1, 1, Some("gut")).to_string().as_bytes());
    assert_eq!(run(), 1);
    let file = phone.home().join("data/profiles.json");
    let stored = fs::read(&file).unwrap();
    let receipts = phone
        .home()
        .join(format!("data/sync/profiles/{}", key.vault_id()));
    let receipts = || {
        let scope = fs::read_dir(&receipts).unwrap().next().unwrap().unwrap();
        let files = fs::read_dir(scope.path()).unwrap();
        files
            .filter(|f| f.as_ref().unwrap().file_name() != "cursor")
            .count()
    };
    assert_eq!(receipts(), 1);
    for change in bad {
        phone.world.put(&key, change.to_string().as_bytes());
        assert_eq!(run(), 0, "{change}");
        assert_eq!(names(&phone), ["gut"], "{change}");
        assert_eq!(fs::read(&file).unwrap(), stored, "{change}");
        assert_eq!(receipts(), 1, "no receipt for {change}");
    }
    // Every name Swift knows is fine, and only `hotkey` may be missing.
    let engines = ["standard", "parakeet", "cohere", "appleSpeech"];
    let targets = [
        "pasteAndCopy",
        "clipboardOnly",
        "webhookEvent",
        "localCommand",
    ];
    for (n, (engine, delivery)) in engines.into_iter().zip(targets).enumerate() {
        let name = format!("gut {n}");
        let mut next = change(3 + n as u64, 3, Some(&name));
        next["profile"]["sttEngine"] = json!(engine);
        next["profile"]["delivery"] = json!(delivery);
        next["profile"].as_object_mut().unwrap().remove("hotkey");
        next["profile"]
            .as_object_mut()
            .unwrap()
            .remove("selfCorrection");
        phone.world.put(&key, next.to_string().as_bytes());
        assert_eq!(run(), 1, "{next}");
        assert_eq!(names(&phone), [name]);
    }
}

#[test]
fn new_words_move_everything_and_empty_the_old_vaults() {
    let phone = Phone::paired();
    phone.share(true);
    phone.sync(json!({"op":"syncOptions","profiles":true}));
    phone
        .local(json!({"op":"addWord","word":"Eisvogel"}), "")
        .unwrap();
    phone.dictate("Milch kaufen");
    phone.sync(json!({"op":"syncRun"}));
    let old = phone.uri();
    let vaults = [
        pairing(&old).key,
        side(&old, LANES[0]),
        side(&old, LANES[1]),
    ];
    phone.world.put(
        &vaults[2],
        change(1, 1, Some("Mail")).to_string().as_bytes(),
    );

    // Without the old vault's last changes nothing may be given up.
    *phone.world.broken.borrow_mut() = Some("GET".into());
    assert_eq!(phone.try_sync(json!({"op":"syncRotate"})), Err("relay"));
    assert_eq!(phone.uri(), old);
    *phone.world.broken.borrow_mut() = Some("DELETE".into());
    let status = phone.sync(json!({"op":"syncRotate"}));
    assert_eq!(
        (&status["paired"], &status["cleanup"]),
        (&json!(true), &json!(true))
    );
    assert_eq!(
        (&status["dictations"], &status["profiles"]),
        (&json!(true), &json!(true))
    );
    assert_eq!(names(&phone), ["Mail"], "read before leaving");
    let new = phone.uri();
    assert_ne!(new, old);
    assert!(!phone.world.open(&vaults[0]).is_empty());
    let files = fs::read_dir(phone.home().join("data/sync")).unwrap();
    for file in files.map(|f| f.unwrap().path()).filter(|p| p.is_file()) {
        let bytes = fs::read(&file).unwrap();
        assert!(!bytes.windows(9).any(|w| w == b"tell-sync"), "{file:?}");
    }

    *phone.world.broken.borrow_mut() = None;
    phone.sync(json!({"op":"syncRun"}));
    assert_eq!(phone.sync(json!({"op":"syncStatus"}))["cleanup"], false);
    for key in &vaults {
        assert!(phone.world.open(key).is_empty());
    }
    let moved = json!(phone.world.open(&pairing(&new).key)).to_string();
    assert!(moved.contains("glossaryTerm"));
    assert_eq!(phone.world.open(&side(&new, LANES[1])).len(), 1);
}

#[test]
fn confirmed_reset_replaces_a_vault_with_a_permanently_unreadable_packet() {
    let phone = Phone::paired();
    let old = pairing(&phone.uri()).key;
    phone
        .local(json!({"op":"addWord","word":"Eisvogel"}), "")
        .unwrap();
    phone.world.put(&old, b"unreadable");
    for _ in 0..2 {
        assert_eq!(
            phone.try_sync(json!({"op":"syncRotate"})),
            Err("quarantined")
        );
        assert_eq!(pairing(&phone.uri()).key.vault_id(), old.vault_id());
    }
    assert_eq!(phone.sync(json!({"op":"syncErase"}))["paired"], true);
    assert!(phone.world.open(&old).is_empty());
    assert_eq!(phone.sync(json!({"op":"syncDisconnect"}))["paired"], false);
    phone.sync(json!({"op":"syncCreate"}));
    let new = pairing(&phone.uri()).key;
    assert_ne!(new.vault_id(), old.vault_id());
    phone.sync(json!({"op":"syncRun"}));
    assert_eq!(
        phone.local(json!({"op":"library"}), "").unwrap()["words"],
        json!(["Eisvogel"])
    );
    assert!(!phone.world.open(&new).is_empty());
    assert!(phone.world.open(&old).is_empty());
}

#[test]
fn erasing_stops_the_uploads_first_and_can_be_repeated() {
    let phone = Phone::paired();
    phone.share(true);
    phone
        .local(json!({"op":"addWord","word":"Eisvogel"}), "")
        .unwrap();
    phone.dictate("Milch kaufen");
    phone.sync(json!({"op":"syncRun"}));
    phone.dictate("Wartet noch");
    let uri = phone.uri();
    *phone.world.broken.borrow_mut() = Some("DELETE".into());
    assert_eq!(phone.try_sync(json!({"op":"syncErase"})), Err("relay"));
    assert_eq!(phone.sync(json!({"op":"syncStatus"}))["dictations"], false);
    assert!(phone.queue().is_empty());
    *phone.world.broken.borrow_mut() = None;
    let status = phone.sync(json!({"op":"syncErase"}));
    assert_eq!(
        (&status["paired"], &status["last"]),
        (&json!(true), &Value::Null)
    );
    for key in [
        pairing(&uri).key,
        side(&uri, LANES[0]),
        side(&uri, LANES[1]),
    ] {
        assert!(phone.world.open(&key).is_empty());
    }
    let library = phone.local(json!({"op":"library"}), "").unwrap();
    assert_eq!(library["entries"].as_array().unwrap().len(), 2);
    assert_eq!(library["words"], json!(["Eisvogel"]));
    // An explicit run fills the vault again.
    let ran = phone.sync(json!({"op":"syncRun"}));
    assert_eq!(ran, json!({"uploaded":1,"downloaded":0}));
}

#[test]
fn unreadable_outbox_fails_revocation_and_never_revives_stale_deliveries_on_both_lanes() {
    let phone = Phone::paired();
    phone.share(true);
    phone.agent(true, false);
    phone.dictate("Alte Nachricht");
    assert_eq!(phone.queue().len(), 2);

    let outbox = phone.home().join("data/sync/outbox.json");
    let saved = fs::read(&outbox).unwrap();

    // 1. Corrupt/unreadable outbox must propagate an error on revocation instead
    // of pretending the queue was empty and succeeding.
    fs::write(&outbox, b"{broken").unwrap();
    assert_eq!(
        phone.try_sync(json!({"op":"syncOptions","dictations":false})),
        Err("storage")
    );
    assert_eq!(
        phone.try_sync(json!({"op":"syncAgentSet","dictations":false,"meetings":false})),
        Err("storage")
    );
    // Turning back on while the queue is still unreadable is also refused.
    assert_eq!(
        phone.try_sync(json!({"op":"syncOptions","dictations":true})),
        Err("storage")
    );
    assert_eq!(
        phone.try_sync(json!({"op":"syncAgentSet","dictations":true,"meetings":false})),
        Err("storage")
    );

    // 2. Even if the old outbox becomes readable again after the failed sweep,
    // re-enabling either lane must purge stale deliveries BEFORE enabling.
    fs::write(&outbox, &saved).unwrap();
    // Simulate switches having been saved as false before the failed sweep:
    // the options/endpoint files are now false while the old outbox still holds
    // both queued items.
    phone.sync(json!({"op":"syncOptions","dictations":true}));
    assert_eq!(phone.sync(json!({"op":"syncStatus"}))["waiting"], 0);
    assert_eq!(phone.sync(json!({"op":"syncRun"})), json!({"uploaded":0,"downloaded":0}));
    assert!(phone.shared_dictations().is_empty());

    phone.sync(json!({"op":"syncAgentSet","dictations":true,"meetings":false}));
    assert_eq!(phone.sync(json!({"op":"syncAgent"}))["waiting"], 0);
    assert_eq!(phone.deliver()["sent"], 0);
    assert!(phone.world.posts.borrow().is_empty());

    // 3. Simultaneous revoke + enable (dictations true->false, meetings false->true)
    // with an unreadable outbox must still persist dictations=false and keep meetings=false.
    phone.share(false);
    phone.dictate("Noch eine Nachricht");
    assert_eq!(phone.sync(json!({"op":"syncAgent"}))["waiting"], 1);
    let saved2 = fs::read(&outbox).unwrap();
    fs::write(&outbox, b"{broken").unwrap();
    assert_eq!(
        phone.try_sync(json!({"op":"syncAgentSet","dictations":false,"meetings":true})),
        Err("storage")
    );
    let agent = phone.sync(json!({"op":"syncAgent"}));
    assert_eq!((&agent["dictations"], &agent["meetings"]), (&json!(false), &json!(false)));
    fs::write(&outbox, &saved2).unwrap();
    assert_eq!(phone.deliver()["sent"], 0);
    assert!(phone.world.posts.borrow().is_empty());
}

/// Offline from the first try to the reconnect, with a dictation that first was not understood.
#[test]
fn a_dictation_understood_only_later_arrives_exactly_once_after_the_reconnect() {
    let phone = Phone::paired();
    phone.share(true);
    phone.agent(true, false);
    phone
        .local(json!({"op":"setLanguages","languages":"de"}), "")
        .unwrap();
    let id = phone.local(json!({"op":"begin"}), "").unwrap()["id"].clone();
    let name = id.as_str().unwrap();
    phone.tell.borrow_mut().append(name, &[2500; 8000]).unwrap();
    phone
        .local(json!({"op":"seal","id":id,"interrupted":false}), "")
        .unwrap();
    let decode = json!({"op":"decode","id":id,"clean":true});
    let quiet = phone.world.traffic();
    for _ in 0..3 {
        let reply = phone.local(decode.clone(), "Привет.");
        assert_eq!(reply, Err("notUnderstood"));
        assert_eq!(phone.deliver(), json!({"sent":0,"next":null}));
    }
    assert!(phone.queue().is_empty());
    assert_eq!(phone.world.traffic(), quiet, "nothing about it left the phone");

    phone
        .local(json!({"op":"setLanguages","languages":"de,ru"}), "")
        .unwrap();
    phone.local(decode.clone(), "Привет.").unwrap();
    assert_eq!(phone.local(decode, "Привет."), Err("session"));
    assert_eq!(phone.queue().len(), 2, "one for the vault, one for the agent");
    *phone.world.broken.borrow_mut() = Some("PUT".into());
    for _ in 0..3 {
        phone.world.answers.borrow_mut().push_back(Err("network"));
        let reply = phone.deliver();
        assert_eq!(reply["sent"], 0);
        assert!(reply["next"].as_f64().unwrap() > 0.0, "it tries again by itself");
        assert_eq!(phone.queue().len(), 2);
        phone.hurry();
    }
    *phone.world.broken.borrow_mut() = None;
    assert_eq!(phone.deliver(), json!({"sent":2,"next":null}));
    assert_eq!(phone.deliver(), json!({"sent":0,"next":null}));
    let arrived = phone.shared_dictations();
    assert_eq!(arrived.len(), 1);
    assert_eq!(arrived[0]["text"], "Привет.");
    let posts = phone.world.posts.borrow();
    let ids: Vec<_> = posts.iter().map(|p| p.json()["id"].clone()).collect();
    assert_eq!(ids.len(), 4, "three failures and one success");
    assert!(ids.iter().all(|id| *id == ids[0]), "the same event every time");
}
