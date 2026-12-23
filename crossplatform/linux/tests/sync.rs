//! Geräte-Sync unter Linux: Schlüsselbund, 0600-Datei, Relay über `curl`, und beides in der fertigen Binärdatei.
//!
//! `storage_model` läuft als Modell (Zufallsläufe) über die echten Routen, die echte Versiegelung und das echte
//! D-Bus-Protokoll. Der Schlüsselbund ist ein Nachbau mit steuerbarem Zustand, das Relay liegt im Speicher. Invarianten:
//!   S1  Gesperrt, gestört oder nicht startbar heißt zu: Nichts wird angelegt oder geändert, kein Klartext entsteht.
//!   S2  Eine im Schlüsselbund versiegelte Kopplung wird nie zur Klartext-Datei, auch nicht ohne Schlüsselbund. Umgekehrt
//!       zieht eine Datei beim nächsten Schreiben in den Schlüsselbund um.
//!   S3  Lesbar ist die Kopplung genau dann, wenn sie als Datei liegt oder der Bund offen und ihr Eintrag da ist. Unlesbar
//!       heißt `phase: "error"` und 409 auf jedem Weg, der den Schlüssel braucht oder ersetzt.
//!   S4  `GET /api/sync` nennt nie Wörter, Link oder QR-Code. `warning` steht genau dann da, wenn der Schlüssel als Datei
//!       liegt oder dort landen würde.
//!   S5  `onlyIfUnreadable` entfernt nie eine lesbare Kopplung und legt eine unlesbare Byte für Byte beiseite.
//!   S6  Tell ändert, ersetzt und löscht im Schlüsselbund nichts und öffnet keinen Dialog.
//!   S7  Auf der Platte stehen die Wörter nur in `pairing.json` im Datei-Modus, der Schlüssel des Bunds nirgends. Alles 0600.
//!   S8  „Tresor leeren“ und „Schlüssel wechseln“ lassen den alten Tresor leer zurück.
//!
//! Die übrigen Tests fahren `curl` gegen ein Relay mit echtem TLS auf 127.0.0.1 (`support/relay.py`; braucht `python3`,
//! `openssl` und `curl`). Das echte Relay erreicht keiner.

mod support;

use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    fs,
    io::{BufRead, BufReader},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use support::{
    eventually, http,
    keyring::{FakeKeyring, Mode},
    Rng,
};
use tell_core::connections::Sealer;
use tell_desktop::{
    extensions::SyncRunner,
    server::{App, Extensions, Platform, RpcError},
    sync::{sync_once, RelayClient, RelayHttp, SyncError, SyncKey, SyncPairing, SyncReport},
};
use tell_linux::{
    relay_http::CurlHttp,
    sealer::LinuxSealer,
    sync::{CurlRunner, LinuxSync, FILE_NOTICE, FILE_WARNING},
};
use url::Url;

// MARK: Modell

/// Relay im Speicher
#[derive(Clone, Default)]
struct MemRelay(Arc<Mutex<BTreeMap<String, Vec<(u64, String, Vec<u8>)>>>>);

impl MemRelay {
    fn count(&self, key: &SyncKey) -> usize {
        self.0.lock().unwrap().get(&key.vault_id()).map_or(0, Vec::len)
    }
}

impl RelayHttp for MemRelay {
    fn request(&self, method: &str, url: &Url, _: &str, _: Option<&str>, body: &[u8]) -> tell_desktop::sync::Result<(u32, Vec<u8>)> {
        let path: Vec<&str> = url.path().trim_matches('/').split('/').collect();
        let mut all = self.0.lock().unwrap();
        let blobs = all.entry(path[2].into()).or_default();
        let answer = |v: Value| Ok((200, v.to_string().into_bytes()));
        match (method, path.get(4)) {
            ("PUT", Some(name)) => {
                let seq = blobs.last().map_or(1, |b| b.0 + 1);
                blobs.push((seq, name.to_string(), body.into()));
                Ok((201, vec![]))
            }
            ("GET", Some(name)) => Ok(blobs.iter().find(|b| b.1 == *name).map_or((404, vec![]), |b| (200, b.2.clone()))),
            ("GET", None) => {
                let after: u64 = url.query_pairs().find(|(k, _)| k == "after").map_or(0, |(_, v)| v.parse().unwrap());
                let new: Vec<_> = blobs.iter().filter(|b| b.0 > after).collect();
                let items: Vec<_> = new.iter().map(|b| json!({"name": b.1, "size": b.2.len(), "seq": b.0.to_string()})).collect();
                answer(json!({"items": items, "next": new.last().map_or(after, |b| b.0).to_string(), "more": false}))
            }
            ("DELETE", None) => {
                let names = serde_json::from_slice::<Value>(body).unwrap()["names"].clone();
                blobs.retain(|b| !names.as_array().unwrap().contains(&json!(b.1)));
                answer(json!({"deleted": names.as_array().unwrap().len()}))
            }
            _ => Ok((404, vec![])),
        }
    }
}

struct MemRunner(MemRelay);
impl SyncRunner for MemRunner {
    fn run_once(&self, home: &Path, pairing: &SyncPairing) -> Result<SyncReport, String> {
        sync_once(home, &RelayClient::new(pairing, self.0.clone()).unwrap()).map_err(|e| e.to_string())
    }
    fn clear_vault(&self, pairing: &SyncPairing) -> Result<usize, String> {
        RelayClient::new(pairing, self.0.clone()).unwrap().clear_all().map_err(|e| e.to_string())
    }
}

struct Quiet;
impl Platform for Quiet {
    fn status(&self) -> Value {
        json!({})
    }
}

struct Fix {
    tmp: tempfile::TempDir,
    keyring: FakeKeyring,
    relay: MemRelay,
    app: App,
}

impl Fix {
    fn new(mode: Mode) -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let (home, relay) = (tmp.path().join("tell"), MemRelay::default());
        fs::create_dir_all(home.join("data")).unwrap();
        fs::write(home.join("data/glossary.json"), br#"{"terms":["Tell"],"aliases":{}}"#).unwrap();
        let keyring = FakeKeyring::start(tmp.path(), mode);
        let sealer = LinuxSealer { pairing: home.join("data/sync/pairing.json"), bus: keyring.address.clone() };
        let sync = LinuxSync::with_interval(&home, sealer, Arc::new(MemRunner(relay.clone())), Duration::from_secs(3600));
        let app = App::new(&home, Arc::new(Quiet), Extensions { sync: Some(Arc::new(sync)), ..Extensions::default() });
        Self { tmp, keyring, relay, app }
    }
    fn home(&self) -> PathBuf {
        self.tmp.path().join("tell")
    }
    fn pairing(&self) -> PathBuf {
        self.home().join("data/sync/pairing.json")
    }
    fn bytes(&self) -> Option<Vec<u8>> {
        fs::read(self.pairing()).ok()
    }
    fn call(&self, method: &str, path: &str, body: Value) -> Result<Value, (u16, String)> {
        self.app.route(method, path, &body).map_err(|RpcError(code, m)| (code, m))
    }
    fn status(&self) -> Value {
        self.call("GET", "/api/sync", Value::Null).unwrap()
    }
}

#[derive(Clone, Debug, PartialEq)]
enum Disk {
    None,
    File(Words),
    /// Wörter und Nummer des Eintrags im Schlüsselbund
    Sealed(Words, usize),
}
type Words = String;

struct Model {
    disk: Disk,
    mode: Mode,
}

impl Model {
    fn readable(&self, keyring: &FakeKeyring) -> bool {
        match self.disk {
            Disk::Sealed(_, item) => self.mode == Mode::Open && !keyring.state.lock().unwrap().items[item].0.is_empty(),
            _ => true,
        }
    }
    /// Wohin eine Kopplung mit diesen Wörtern jetzt geschrieben würde. `None`: gar nicht.
    fn target(&self, words: &str, keyring: &FakeKeyring) -> Option<Disk> {
        match (self.mode, &self.disk) {
            (Mode::Open, _) => {
                let items = &keyring.state.lock().unwrap().items;
                Some(Disk::Sealed(words.into(), items.iter().position(|i| !i.0.is_empty()).unwrap_or(items.len())))
            }
            (Mode::Absent, Disk::Sealed(..)) => None,
            (Mode::Absent, _) => Some(Disk::File(words.into())),
            _ => None,
        }
    }
    fn words(&self) -> Option<&str> {
        match &self.disk {
            Disk::None => None,
            Disk::File(w) | Disk::Sealed(w, _) => Some(w),
        }
    }
}

fn files(dir: &Path) -> Vec<PathBuf> {
    fs::read_dir(dir).into_iter().flatten().flatten().flat_map(|e| if e.path().is_dir() { files(&e.path()) } else { vec![e.path()] }).collect()
}

fn holds(bytes: &[u8], needle: &str) -> bool {
    bytes.windows(needle.len()).any(|w| w == needle.as_bytes())
}

fn check(f: &Fix, m: &Model, seen: &[String]) -> Result<(), String> {
    let ok = |cond: bool, what: String| if cond { Ok(()) } else { Err(what) };
    // S4, S3
    let status = f.status();
    let text = status.to_string();
    for words in seen {
        ok(!text.contains(words.as_str()) && !text.contains(&words.replace(' ', "-")), format!("S4 Wörter im Status: {text}"))?;
    }
    ok(!["tell-sync:", "<svg", "recovery_words"].iter().any(|k| text.contains(k)), format!("S4 Geheimnis im Status: {text}"))?;
    let readable = m.readable(&f.keyring);
    let phase = if m.disk == Disk::None { "off" } else if readable { "idle" } else { "error" };
    ok(status["phase"] == phase, format!("S3 Phase {} statt {phase}", status["phase"]))?;
    let (place, warning) = match m.disk {
        Disk::File(_) => (json!("file"), json!(FILE_WARNING)),
        Disk::Sealed(..) => (json!("keyring"), Value::Null),
        Disk::None => (Value::Null, if m.mode == Mode::Absent { json!(FILE_NOTICE) } else { Value::Null }),
    };
    ok(status["keyStorage"] == place && status["warning"] == warning, format!("S4 Ablage {} / {}", status["keyStorage"], status["warning"]))?;
    // S6
    let state = f.keyring.state.lock().unwrap();
    ok(state.forbidden.is_empty(), format!("S6 {:?}", state.forbidden))?;
    // S7, S1, S2
    for path in files(&f.home().join("data/sync")) {
        let bytes = fs::read(&path).unwrap();
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        let is_pairing = path == f.pairing();
        ok(!path.to_string_lossy().contains(".relay-"), format!("S7 {path:?} blieb liegen"))?;
        ok(!path.to_string_lossy().contains("pairing.json") || mode == 0o600, format!("S7 {path:?} hat Rechte {mode:o}"))?;
        for words in seen {
            let allowed = is_pairing && m.disk == Disk::File(words.clone());
            ok(allowed || !holds(&bytes, &words.replace(' ', "-")) && !holds(&bytes, words), format!("S1/S2/S7 Klartext in {path:?}"))?;
        }
        for (_, secret) in &state.items {
            ok(!holds(&bytes, std::str::from_utf8(secret).unwrap()), format!("S7 Schlüssel des Bunds in {path:?}"))?;
        }
    }
    Ok(())
}

const STEPS: usize = 70;

fn walk(seed: u64) -> Result<(), String> {
    let mut rng = Rng::new(seed);
    let modes = [Mode::Open, Mode::Open, Mode::Absent, Mode::Locked, Mode::LockedHidden, Mode::Broken, Mode::StartFails];
    let mut m = Model { disk: Disk::None, mode: modes[rng.below(modes.len())] };
    let f = Fix::new(m.mode);
    let (mut trace, mut seen) = (vec![], vec![]);
    for step in 0..STEPS {
        let before = f.bytes();
        let items = f.keyring.state.lock().unwrap().items.clone();
        let asides = |f: &Fix| files(&f.home().join("data")).into_iter().filter(|p| p.to_string_lossy().contains(".broken-")).collect::<Vec<_>>();
        let kept = asides(&f);
        let pick = rng.below(16);
        trace.push((pick, m.mode));
        let fail = |what: String| Err(format!("Seed {seed}, Schritt {step}: {what}\nSpur {trace:?}"));
        let readable = m.readable(&f.keyring);
        let was = m.words().map(str::to_owned);
        let code = |r: &Result<Value, (u16, String)>| r.as_ref().map_or_else(|e| e.0, |_| 200);
        // Erwartete Antwort und neuer Stand
        let mut want = 200;
        let got = match pick {
            0..=3 => {
                m.mode = modes[rng.below(modes.len())];
                f.keyring.set(m.mode);
                Ok(Value::Null)
            }
            // Jemand löscht den Eintrag im Schlüsselbund. Leere Merkmale: Nummern bleiben, gefunden wird er nicht mehr.
            4 => {
                for item in &mut f.keyring.state.lock().unwrap().items {
                    item.0.clear();
                }
                Ok(Value::Null)
            }
            5..=7 => {
                let key = SyncKey::from_root([rng.below(256) as u8; 16]);
                let link = rng.below(2) == 0;
                let input = if link { SyncPairing::new(key.clone(), None).unwrap().uri() } else { key.phrase() };
                let fresh = pick == 5;
                let target = m.target("", &f.keyring);
                let r = if fresh { f.call("POST", "/api/sync/create", json!({})) } else { f.call("POST", "/api/sync/pair", json!({"input": input})) };
                if !readable {
                    want = 409;
                } else if let Some(target) = target {
                    let words = if fresh { r.as_ref().map_or(String::new(), |v| v["recovery_words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap()).collect::<Vec<_>>().join(" ")) } else { key.phrase() };
                    seen.push(words.clone());
                    m.disk = match target { Disk::Sealed(_, i) => Disk::Sealed(words, i), _ => Disk::File(words) };
                } else {
                    want = 500;
                }
                r
            }
            8 | 9 => {
                let bg = rng.below(2) == 0;
                let r = if pick == 8 { f.call("POST", "/api/sync/now", json!({})) } else { f.call("POST", "/api/sync/background", json!({"enabled": bg})) };
                match &was {
                    None => want = 400,
                    Some(_) if !readable => want = 409,
                    Some(words) => match m.target(words, &f.keyring) {
                        Some(target) => {
                            m.disk = target;
                            if pick == 9 && r.as_ref().is_ok_and(|v| v["background"] != bg) {
                                return fail(format!("background nicht übernommen: {r:?}"));
                            }
                        }
                        None => {
                            if pick == 9 {
                                want = 500;
                            }
                        }
                    },
                }
                r
            }
            10 | 11 => {
                let r = if pick == 10 { f.call("POST", "/api/sync/recovery-words", json!({"confirm": true})) } else { f.call("POST", "/api/sync/pairing", json!({})) };
                match &was {
                    None => want = 400,
                    Some(_) if !readable => want = 409,
                    Some(words) => {
                        let v = r.as_ref().map_err(|e| format!("{e:?}"))?;
                        let shown = if pick == 10 { v["recovery_words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap()).collect::<Vec<_>>().join(" ") } else { v["pairingUri"].as_str().unwrap().trim_start_matches("tell-sync://v1/").split('?').next().unwrap().replace('-', " ") };
                        if shown != *words {
                            return fail("falsche Wörter".into());
                        }
                    }
                }
                r
            }
            12 => {
                let r = f.call("POST", "/api/sync/disable", json!({"onlyIfUnreadable": true}));
                let removed = r.as_ref().is_ok_and(|v| v["removed"] == true);
                if removed != (was.is_some() && !readable) {
                    return fail(format!("S5 removed={removed}, lesbar={readable}"));
                }
                if removed {
                    m.disk = Disk::None;
                    let new: Vec<_> = asides(&f).into_iter().filter(|p| !kept.contains(p)).collect();
                    if new.len() != 1 || fs::read(&new[0]).ok() != before {
                        return fail(format!("S5 nicht unverändert beiseitegelegt: {new:?}"));
                    }
                }
                r
            }
            13 => {
                m.disk = Disk::None;
                f.call("POST", "/api/sync/disable", json!({}))
            }
            _ => {
                let clear = pick == 14;
                let r = if clear { f.call("POST", "/api/sync/clear-vault", json!({"confirm": "LEEREN"})) } else { f.call("POST", "/api/sync/rotate-key", json!({"confirm": true})) };
                match &was {
                    None => want = 400,
                    Some(_) if !readable => want = 409,
                    Some(old) => {
                        if clear {
                            m.disk = Disk::None;
                        } else if let Some(target) = m.target("", &f.keyring) {
                            let words = r.as_ref().map_or(String::new(), |v| v["recovery_words"].as_array().unwrap().iter().map(|w| w.as_str().unwrap()).collect::<Vec<_>>().join(" "));
                            seen.push(words.clone());
                            m.disk = match target { Disk::Sealed(_, i) => Disk::Sealed(words, i), _ => Disk::File(words) };
                        } else {
                            want = 500;
                        }
                        if f.relay.count(&SyncKey::from_phrase(old).unwrap()) != 0 {
                            return fail("S8 alter Tresor nicht leer".into());
                        }
                    }
                }
                r
            }
        };
        if code(&got) != want {
            return fail(format!("S3 {want} erwartet, kam {got:?}"));
        }
        if let Err((_, message)) = &got {
            if seen.iter().any(|w| message.contains(w.as_str())) || message.contains("tell-sync:") {
                return fail(format!("S4 Geheimnis in der Meldung: {message}"));
            }
        }
        // S1: Zu heißt zu. Verschwinden darf die Datei nur, wenn der Nutzer sie entfernt.
        if !matches!(m.mode, Mode::Open | Mode::Absent) || want != 200 {
            let after = f.bytes();
            if after != before && !(after.is_none() && matches!(pick, 12..=14)) {
                return fail("S1 Datei trotz gesperrtem Schlüsselbund oder Fehler geändert".into());
            }
        }
        // S6: Vorhandene Einträge bleiben, wie sie sind
        let now = f.keyring.state.lock().unwrap().items.clone();
        if pick != 4 && now[..items.len().min(now.len())] != items[..] {
            return fail("S6 Eintrag im Schlüsselbund geändert".into());
        }
        if let Err(what) = check(&f, &m, &seen) {
            return fail(what);
        }
    }
    Ok(())
}

#[test]
fn storage_model() {
    let seeds: Vec<u64> = (1..=80).collect();
    let failures: Vec<String> = std::thread::scope(|s| {
        let parts: Vec<_> = seeds.chunks(10).map(|part| s.spawn(move || part.iter().filter_map(|seed| walk(*seed).err()).collect::<Vec<_>>())).collect();
        parts.into_iter().flat_map(|p| p.join().unwrap()).collect()
    });
    assert!(failures.is_empty(), "{} Läufe verletzt, der erste:\n{}", failures.len(), failures[0]);
}

#[test]
fn a_silent_keyring_fails_closed_within_seconds() {
    let f = Fix::new(Mode::Silent);
    let started = Instant::now();
    let (code, message) = f.call("POST", "/api/sync/create", json!({})).unwrap_err();
    assert_eq!(code, 500);
    assert!(message.starts_with("Sync-Schlüssel nicht gespeichert: ") && message.contains("keine Antwort"), "{message}");
    assert_eq!(f.bytes(), None, "nichts geschrieben");
    assert!(started.elapsed() < Duration::from_secs(8), "{:?}", started.elapsed());
}

#[test]
fn no_session_bus_counts_as_no_keyring_but_never_downgrades() {
    let f = Fix::new(Mode::Open);
    let secret = SyncKey::from_root([7; 16]);
    f.call("POST", "/api/sync/pair", json!({"input": secret.phrase()})).unwrap();
    let sealed = f.bytes().unwrap();
    // Derselbe Ordner, gestartet ohne Sitzungs-Bus (etwa über SSH)
    let home = f.home();
    let sealer = LinuxSealer::new(&home, &|_| None);
    assert!(sealer.protect(b"neu").is_err(), "auch ein direktes Schreiben wird nicht zur Klartext-Datei");
    let sync = LinuxSync::with_interval(&home, sealer, Arc::new(MemRunner(f.relay.clone())), Duration::from_secs(3600));
    let app = App::new(&home, Arc::new(Quiet), Extensions { sync: Some(Arc::new(sync)), ..Extensions::default() });
    let status = app.route("GET", "/api/sync", &Value::Null).unwrap_or_else(|_| panic!());
    assert_eq!((&status["phase"], &status["keyStorage"]), (&json!("error"), &json!("keyring")));
    assert!(status["lastError"].as_str().unwrap().contains("kein Schlüsselbund erreichbar"), "{status}");
    for (path, body) in [("create", json!({})), ("pair", json!({"input": secret.phrase()})), ("rotate-key", json!({"confirm": true}))] {
        assert!(matches!(app.route("POST", &format!("/api/sync/{path}"), &body), Err(RpcError(409, _))), "{path}");
    }
    assert_eq!(f.bytes(), Some(sealed));
}

// MARK: Relay mit TLS

struct Relay {
    dir: tempfile::TempDir,
    child: Child,
}

impl Relay {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/support/relay.py");
        let child = Command::new("python3").arg("-I").arg(script).arg(dir.path()).spawn().expect("python3");
        let relay = Self { dir, child };
        eventually("Relay bereit", || relay.path("port").exists());
        relay
    }
    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }
    fn mode(&self, mode: &str) {
        fs::write(self.path("mode"), mode).unwrap();
    }
    fn log(&self) -> Vec<Value> {
        fs::read_to_string(self.path("log")).unwrap_or_default().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
    }
    fn argv(&self) -> String {
        fs::read_to_string(self.path("argv")).unwrap_or_default()
    }
    /// Der Zugang aus dem Produkt, nur mit dem `curl`, das hierher führt
    fn client(&self, home: &Path) -> CurlHttp {
        CurlHttp { program: self.path("bin/curl"), ..CurlHttp::new(home) }
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Prozesse, deren Argumente oder Umgebung `needle` enthalten
fn processes_with(needle: &str) -> usize {
    fs::read_dir("/proc").unwrap().flatten().filter(|e| ["cmdline", "environ"].iter().any(|f| fs::read(e.path().join(f)).is_ok_and(|b| holds(&b, needle)))).count()
}

const AT: &str = "https://localhost/v1/vault/x/blobs/a";

#[test]
fn only_https_and_nothing_is_started_otherwise() {
    let relay = Relay::start();
    let home = tempfile::tempdir().unwrap();
    let client = relay.client(home.path());
    for url in ["http://localhost/v1/vault/x/blobs", "http://127.0.0.1/", "ftp://localhost/", "file:///etc/passwd", "https://u:p@localhost/", "https://u@localhost/"] {
        assert!(matches!(client.request("GET", &Url::parse(url).unwrap(), "t", None, &[]), Err(SyncError::Response)), "{url}");
    }
    assert!(client.request("GET", &Url::parse(AT).unwrap(), "t\nurl = \"https://localhost/b\"", None, &[]).is_err(), "Zeilenumbruch im Token");
    assert_eq!((relay.argv().as_str(), relay.log().len()), ("", 0), "curl lief trotzdem");
}

#[test]
fn an_untrusted_certificate_and_a_redirect_end_the_request() {
    let relay = Relay::start();
    let home = tempfile::tempdir().unwrap();
    let url = Url::parse(AT).unwrap();
    // Ohne die Testwurzel gelten die Zertifikate des Systems. Auch `insecure` in der ~/.curlrc ändert daran nichts.
    let curl = home.path().join("curl-ohne-wurzel");
    fs::write(home.path().join(".curlrc"), "insecure\n").unwrap();
    fs::write(&curl, format!("#!/bin/sh\nexport HOME='{}' TEST_CA=/etc/ssl/certs/ca-certificates.crt\nexec '{}' \"$@\"\n", home.path().display(), relay.path("bin/curl").display())).unwrap();
    fs::set_permissions(&curl, fs::Permissions::from_mode(0o755)).unwrap();
    let strict = CurlHttp { program: curl, ..relay.client(home.path()) };
    let error = strict.request("PUT", &url, "t", None, b"x").unwrap_err().to_string();
    assert!(error.contains("TLS-Zertifikat"), "{error}");
    assert!(relay.log().is_empty(), "Token ging an ein fremdes Zertifikat");
    // Falscher Name im Zertifikat
    let other = relay.client(home.path()).request("GET", &Url::parse("https://127.0.0.1/v1/vault/x/blobs").unwrap(), "t", None, &[]);
    assert!(other.unwrap_err().to_string().contains("TLS-Zertifikat") && relay.log().is_empty());

    relay.mode("redirect");
    assert_eq!(relay.client(home.path()).request("GET", &url, "t", None, &[]).unwrap().0, 302);
    assert_eq!(relay.log().len(), 1, "Umleitung verfolgt: {:?}", relay.log());
}

#[test]
fn token_and_content_never_reach_arguments_or_environment() {
    let relay = Relay::start();
    relay.mode("hold"); // erst nach den Prüfungen antworten: Unter Last dauert die Suche in /proc länger als jede feste Frist
    let home = tempfile::tempdir().unwrap();
    let client = relay.client(home.path());
    let token = SyncKey::from_root([b'x'; 16]).relay_token();
    let content = "inhalt-der-anfrage-".repeat(20);
    let sending = {
        let (client, token, content) = (client.clone(), token.clone(), content.clone());
        std::thread::spawn(move || client.request("PUT", &Url::parse(AT).unwrap(), &token, Some("application/octet-stream"), content.as_bytes()).unwrap().0)
    };
    eventually("Anfrage unterwegs", || !relay.log().is_empty());
    let port = fs::read_to_string(relay.path("port")).unwrap();
    assert!(processes_with(&format!("::127.0.0.1:{port}")) > 0, "die Prüfung sieht das laufende curl");
    assert_eq!((processes_with(&token), processes_with(&content[..19])), (0, 0), "Geheimnis in /proc");
    let upload = files(home.path());
    assert_eq!(upload.len(), 1, "{upload:?}");
    assert_eq!(fs::metadata(&upload[0]).unwrap().permissions().mode() & 0o777, 0o600);
    relay.mode("");
    assert_eq!(sending.join().unwrap(), 201);
    assert_eq!(relay.argv(), "--disable\n--config\n-\n", "in den Argumenten steht nichts sonst");
    assert_eq!((&relay.log()[0]["bearer"], &relay.log()[0]["size"]), (&json!(format!("Bearer {token}")), &json!(content.len())));
    assert!(files(home.path()).is_empty(), "Inhalt blieb liegen");
    assert_eq!(client.request("GET", &Url::parse(AT).unwrap(), &token, None, &[]).unwrap(), (200, content.into_bytes()));
}

#[test]
fn a_stuck_relay_or_curl_leaves_neither_process_nor_file() {
    let relay = Relay::start();
    relay.mode("stall");
    let home = tempfile::tempdir().unwrap();
    let url = Url::parse(AT).unwrap();
    let port = fs::read_to_string(relay.path("port")).unwrap();
    let client = CurlHttp { max_time: Duration::from_secs(1), ..relay.client(home.path()) };
    let error = client.request("PUT", &url, "t", None, b"x").unwrap_err().to_string();
    assert!(error.contains("nicht rechtzeitig"), "{error}");
    assert_eq!(processes_with(&format!("::127.0.0.1:{port}")), 0, "curl hängt noch");
    // Ein `curl`, das seine eigene Grenze missachtet
    let stuck = home.path().join("curl-haengt");
    fs::write(&stuck, "#!/bin/sh\nexec sleep 54321\n").unwrap();
    fs::set_permissions(&stuck, fs::Permissions::from_mode(0o755)).unwrap();
    let started = Instant::now();
    assert!(CurlHttp { program: stuck, ..client }.request("PUT", &url, "t", None, b"x").is_err());
    assert!(started.elapsed() < Duration::from_secs(12), "{:?}", started.elapsed());
    assert_eq!(processes_with("54321"), 0, "Prozess hängt noch");
    assert!(!files(home.path()).iter().any(|p| p.to_string_lossy().contains(".relay-")));
}

#[test]
fn missing_curl_says_so() {
    let home = tempfile::tempdir().unwrap();
    let client = CurlHttp { program: home.path().join("curl"), ..CurlHttp::new(home.path()) };
    assert!(client.request("GET", &Url::parse(AT).unwrap(), "t", None, &[]).unwrap_err().to_string().contains("curl fehlt"));
}

/// Der Runner aus dem Produkt: zwei Geräte über TLS, danach leert eins den Tresor
#[test]
fn two_devices_meet_over_tls_and_clear_vault_empties_it() {
    let relay = Relay::start();
    let pairing = SyncPairing::new(SyncKey::from_root([3; 16]), Some("https://localhost")).unwrap();
    let homes = [tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap()];
    let terms = ["Bremen", "Garmisch"];
    for (home, term) in homes.iter().zip(terms) {
        fs::create_dir_all(home.path().join("data")).unwrap();
        fs::write(home.path().join("data/glossary.json"), json!({"terms": [term], "aliases": {}}).to_string()).unwrap();
    }
    let run = |i: usize| CurlRunner::new(homes[i].path(), relay.client(homes[i].path())).run_once(homes[i].path(), &pairing).unwrap();
    for i in [0, 1, 0] {
        run(i);
    }
    for home in &homes {
        let words = fs::read_to_string(home.path().join("data/glossary.json")).unwrap();
        assert!(terms.iter().all(|t| words.contains(t)), "{words}");
    }
    let runner = CurlRunner::new(homes[0].path(), relay.client(homes[0].path()));
    assert!(runner.clear_vault(&pairing).unwrap() >= 2);
    assert_eq!(RelayClient::new(&pairing, relay.client(homes[0].path())).unwrap().usage().unwrap().count, 0);
    relay.mode("refuse");
    assert_eq!(runner.clear_vault(&pairing).unwrap_err(), "Relay HTTP 401");
}

// MARK: Fertige Binärdatei

struct Device {
    tmp: tempfile::TempDir,
    child: Child,
    port: u16,
    token: String,
}

impl Device {
    /// `tell ui` mit eigenem Ordner. `bus` leer: kein Schlüsselbund auf diesem Rechner.
    fn start(relay: &Relay, bus: &str, term: &str) -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("tell");
        fs::create_dir_all(home.join("data")).unwrap();
        fs::write(home.join("data/glossary.json"), json!({"terms": [term], "aliases": {}}).to_string()).unwrap();
        let path = format!("{}:{}", relay.path("bin").display(), std::env::var("PATH").unwrap());
        let mut child = Command::new(env!("CARGO_BIN_EXE_tell"))
            .args(["ui", "--no-open", "--port", "0", "--json"])
            .env_clear()
            .envs([("HOME", tmp.path()), ("TELL_HOME", &home), ("XDG_RUNTIME_DIR", tmp.path())])
            .envs([("PATH", path.as_str()), ("DBUS_SESSION_BUS_ADDRESS", bus)])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let (mut text, mut info) = (String::new(), Value::Null);
        while info.is_null() && out.read_line(&mut text).unwrap() > 0 {
            info = serde_json::from_str(&text).unwrap_or_default();
        }
        Self { tmp, child, port: info["port"].as_u64().expect("Antwort von tell ui") as u16, token: info["token"].as_str().unwrap().into() }
    }
    fn call(&self, method: &str, path: &str, body: Value) -> (u16, Value) {
        let r = http(self.port, method, path, &[("X-Tell-Token", &self.token)], &body);
        (r.code, r.json())
    }
    fn ok(&self, path: &str, body: Value) -> Value {
        let (code, v) = self.call("POST", path, body);
        assert_eq!(code, 200, "{path}: {v}");
        v
    }
    fn status(&self) -> Value {
        self.call("GET", "/api/sync", Value::Null).1
    }
    fn pairing(&self) -> Vec<u8> {
        fs::read(self.tmp.path().join("tell/data/sync/pairing.json")).unwrap_or_default()
    }
    fn glossary(&self) -> String {
        fs::read_to_string(self.tmp.path().join("tell/data/glossary.json")).unwrap()
    }
}

impl Drop for Device {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn phrase(v: &Value) -> String {
    v["recovery_words"].as_array().expect("12 Wörter").iter().map(|w| w.as_str().unwrap()).collect::<Vec<_>>().join(" ")
}

/// Ein PC mit Schlüsselbund und einer ohne, von der Einrichtung bis zum geleerten Tresor
#[test]
fn two_installed_apps_sync_end_to_end() {
    let relay = Relay::start();
    let bus_dir = tempfile::tempdir().unwrap();
    let keyring = FakeKeyring::start(bus_dir.path(), Mode::Open);
    let a = Device::start(&relay, &keyring.address, "Bremen");
    let b = Device::start(&relay, "", "Garmisch");
    assert_eq!(a.call("GET", "/api/status", Value::Null).1["capabilities"]["sync"], true);
    assert_eq!((&a.status()["phase"], &a.status()["warning"]), (&json!("off"), &Value::Null));
    assert_eq!(b.status()["warning"], FILE_NOTICE);

    let words = phrase(&a.ok("/api/sync/create", json!({"relayUrl": "https://localhost"})));
    let status = a.status();
    assert_eq!((&status["phase"], &status["lastError"], &status["keyStorage"], &status["warning"]), (&json!("idle"), &Value::Null, &json!("keyring"), &Value::Null));
    assert_eq!(phrase(&a.ok("/api/sync/recovery-words", json!({"confirm": true}))), words);
    assert_eq!(a.call("POST", "/api/sync/recovery-words", json!({})).0, 400, "nur mit Bestätigung");
    let link = a.ok("/api/sync/pairing", json!({}));
    assert!(link["qrSvg"].as_str().unwrap().starts_with("<svg"));

    let paired = b.ok("/api/sync/pair", json!({"input": link["pairingUri"]}));
    assert_eq!((&paired["keyStorage"], &paired["warning"], &paired["lastError"]), (&json!("file"), &json!(FILE_WARNING), &Value::Null));
    a.ok("/api/sync/now", json!({}));
    assert!(a.glossary().contains("Garmisch") && b.glossary().contains("Bremen"), "{} {}", a.glossary(), b.glossary());
    let slug = words.replace(' ', "-");
    assert!(!holds(&a.pairing(), &slug) && holds(&b.pairing(), &slug), "im Bund versiegelt, ohne Bund als Datei");
    for d in [&a, &b] {
        let text = d.status().to_string();
        assert!(!text.contains(&slug) && !text.contains(&words) && !text.contains("tell-sync:"), "{text}");
        assert_eq!(fs::metadata(d.tmp.path().join("tell/data/sync/pairing.json")).unwrap().permissions().mode() & 0o777, 0o600);
    }

    // Gesperrt: nichts geht, nichts ändert sich, nach dem Entsperren läuft alles weiter
    let sealed = a.pairing();
    keyring.set(Mode::Locked);
    let status = a.status();
    assert_eq!(status["phase"], "error");
    assert!(status["lastError"].as_str().unwrap().contains("gesperrt"), "{status}");
    for (path, body) in [("now", json!({})), ("pairing", json!({})), ("create", json!({})), ("clear-vault", json!({"confirm": "LEEREN"}))] {
        assert_eq!(a.call("POST", &format!("/api/sync/{path}"), body).0, 409, "{path}");
    }
    assert_eq!(a.pairing(), sealed);
    keyring.set(Mode::Open);
    assert_eq!(a.ok("/api/sync/disable", json!({"onlyIfUnreadable": true}))["removed"], false, "wieder lesbar: bleibt");
    a.ok("/api/sync/now", json!({}));

    // Wechsel: neue Wörter, der alte Tresor ist leer, das andere Gerät koppelt neu
    let next = phrase(&a.ok("/api/sync/rotate-key", json!({"confirm": true})));
    assert_ne!(next, words);
    let old = SyncPairing::new(SyncKey::from_phrase(&words).unwrap(), Some("https://localhost")).unwrap();
    let new = SyncPairing::new(SyncKey::from_phrase(&next).unwrap(), Some("https://localhost")).unwrap();
    let home = tempfile::tempdir().unwrap();
    let count = |p: &SyncPairing| RelayClient::new(p, relay.client(home.path())).unwrap().usage().unwrap().count;
    assert_eq!(count(&old), 0);
    assert!(count(&new) > 0);
    b.ok("/api/sync/pair", json!({"input": new.uri()}));

    assert_eq!(a.call("POST", "/api/sync/clear-vault", json!({"confirm": "leeren"})).0, 400);
    assert!(a.ok("/api/sync/clear-vault", json!({"confirm": "LEEREN"}))["deleted"].as_u64().unwrap() > 0);
    assert_eq!((count(&new), a.status()["phase"].clone(), a.pairing().len()), (0, json!("off"), 0));
    assert!(a.glossary().contains("Bremen"), "lokale Wörter bleiben");

    let argv = relay.argv();
    assert!(!argv.is_empty() && argv.lines().all(|l| ["--disable", "--config", "-"].contains(&l)), "Argumente von curl: {argv}");
    assert!(keyring.state.lock().unwrap().forbidden.is_empty());
}

#[test]
fn privacy_lock_incognito_and_broken_config_block_every_relay_upload() {
    let relay = Relay::start();
    let home = tempfile::tempdir().unwrap();
    fs::create_dir_all(home.path().join("data")).unwrap();
    fs::write(home.path().join("data/glossary.json"), br#"{"terms":["Geheim"],"aliases":{}}"#).unwrap();
    let pairing = SyncPairing::new(SyncKey::from_root([9; 16]), Some("https://localhost")).unwrap();
    let runner = CurlRunner::new(home.path(), relay.client(home.path()));

    // 1. Datenschutzsperre aktiv -> 0 Bytes ans Relay (weder run_once noch clear_vault)
    tell_core::connections::set_privacy_lock(home.path(), true).unwrap();
    let err = runner.run_once(home.path(), &pairing).unwrap_err();
    assert!(err.contains("Datenschutzsperre"), "{err}");
    let clear_err = runner.clear_vault(&pairing).unwrap_err();
    assert!(clear_err.contains("Datenschutzsperre"), "{clear_err}");
    assert!(relay.log().is_empty() && relay.argv().is_empty(), "trotz Datenschutzsperre lief curl");
    tell_core::connections::set_privacy_lock(home.path(), false).unwrap();

    // 2. Inkognito aktiv -> 0 Bytes ans Relay (weder run_once noch clear_vault)
    fs::write(home.path().join("config.json"), br#"{"incognito": true}"#).unwrap();
    let err = runner.run_once(home.path(), &pairing).unwrap_err();
    assert!(err.contains("Inkognito"), "{err}");
    let clear_err = runner.clear_vault(&pairing).unwrap_err();
    assert!(clear_err.contains("Inkognito"), "{clear_err}");
    assert!(relay.log().is_empty() && relay.argv().is_empty(), "trotz Inkognito lief curl");

    // 3. Beschädigte config.json -> fail-closed, 0 Bytes ans Relay (weder run_once noch clear_vault)
    fs::write(home.path().join("config.json"), b"{kaputt").unwrap();
    let err = runner.run_once(home.path(), &pairing).unwrap_err();
    assert!(err.contains("beschädigt"), "{err}");
    let clear_err = runner.clear_vault(&pairing).unwrap_err();
    assert!(clear_err.contains("beschädigt"), "{clear_err}");
    assert!(relay.log().is_empty() && relay.argv().is_empty(), "trotz kaputter config.json lief curl");

    // 4. Sperre aus & Inkognito aus -> Abgleich und Tresor-Leeren klappen wieder
    fs::write(home.path().join("config.json"), br#"{"incognito": false}"#).unwrap();
    let report = runner.run_once(home.path(), &pairing).unwrap();
    assert!(report.uploaded > 0 && !relay.log().is_empty());
    assert!(runner.clear_vault(&pairing).unwrap() > 0);
}

#[test]
fn disabling_background_sync_with_file_pairing_and_locked_keyring_fails_instead_of_faking_off() {
    let f = Fix::new(Mode::Absent);
    f.call("POST", "/api/sync/create", json!({})).unwrap();
    assert_eq!(f.status()["background"], true);
    assert_eq!(f.status()["keyStorage"], "file");
    // Schlüsselbund taucht gesperrt auf: Datei bleibt lesbar, aber Neuschreiben darf nicht still fehlschlagen
    f.keyring.set(Mode::Locked);
    let (code, msg) = f.call("POST", "/api/sync/background", json!({"enabled": false})).unwrap_err();
    assert_eq!(code, 500, "Abschalten durfte nicht still 200 melden: {msg}");
    assert_eq!(f.status()["background"], true, "Hintergrund-Sync blieb an, Status muss ehrlich bleiben");
    // Nach Entsperren klappt das Abschalten und die Kopplung zieht in den Schlüsselbund um
    f.keyring.set(Mode::Open);
    let after = f.call("POST", "/api/sync/background", json!({"enabled": false})).unwrap();
    assert_eq!((&after["background"], &after["keyStorage"]), (&json!(false), &json!("keyring")));
}
