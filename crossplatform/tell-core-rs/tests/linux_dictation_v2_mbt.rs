//! Sicherer Diktatkern unter Linux: echter Dienst mit echten Dateien (`config.json`, `mcp-access.json`, `webhooks.json`,
//! Verlauf). Ersetzt sind nur Mikrofon, Modell, Einfügen, der Desktop (`hyprctl`) und die Netzverbindung der Webhooks.
//!
//! Vier Invarianten, je mit zufälligen Abläufen aus festen Seeds gegen ein kleines Modell geprüft:
//! 1. Ein Diktat in einer geschützten oder (sobald etwas geschützt ist) unbekannten App erreicht weder Agents noch Webhooks.
//! 2. Inkognito hinterlässt keine Datei und keinen Webhook, egal wie das Diktat endet.
//! 3. Jede Aufnahme endet von selbst, auch wenn das Loslassen verloren geht, und behält ihren Text.
//! 4. Stil, Selbstkorrektur und App-Form aus den Einstellungen wirken auf den eingefügten Text.
#![cfg(target_os = "linux")]

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tell_core::asr::{AsrEngine, AsrError, LanguageSelection};
use tell_core::cli::dictation_rules;
use tell_core::context::StyleProfile;
use tell_core::daemon::{request, Daemon, DaemonError, End, Rules, Services, Started, StopCapture, Stopper, MAX_RECORDING};
use tell_core::history::{self, TimeRange};
use tell_core::pipeline::{finish_with, FinishOptions, PostprocessStyle};
use tell_core::platform::{CmdOutput, HotkeyBackend, HotkeyEvent, InjectError, ScriptedRunner, TextInjector, TriggerId};
use tell_core::recorder::RecordingStore;
use tell_core::webhooks::{dictation_created_with, Target, Transport};

const PATIENT: Duration = Duration::from_secs(30);
const PROTECTED: &str = "org.keepassxc.KeePassXC";
const EXCLUDED: &str = "Signal";
const NORMAL: &str = "firefox";

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1)
    }
    fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 16) as usize % n
    }
    fn pick<T: Copy>(&mut self, of: &[T]) -> T {
        of[self.below(of.len())]
    }
}

fn eventually(what: &str, check: impl Fn() -> bool) {
    let deadline = Instant::now() + PATIENT;
    while !check() {
        assert!(Instant::now() < deadline, "nicht eingetreten: {what}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Alles, was der Test vom Rechner sieht und steuert
#[derive(Clone, Default)]
struct World {
    app: Arc<Mutex<Option<&'static str>>>,
    locked: Arc<AtomicBool>,
    said: Arc<Mutex<String>>,
    /// Diktiersprachen wie in `cohere-language`; leer = automatisch
    languages: Arc<Mutex<String>>,
    asr_broken: Arc<AtomicBool>,
    mic_dies: Arc<AtomicBool>,
    refuse_paste: Arc<AtomicBool>,
    open: Arc<AtomicUsize>,
    starts: Arc<AtomicUsize>,
    warm_closes: Arc<AtomicUsize>,
    pasted: Arc<Mutex<Vec<String>>>,
    hints: Arc<Mutex<Vec<String>>>,
    hooked: Arc<Mutex<Vec<String>>>,
    sent: Arc<Mutex<Vec<String>>>,
}

impl TextInjector for World {
    fn name(&self) -> &'static str {
        "test"
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        if self.refuse_paste.load(SeqCst) {
            return Err(InjectError::Unsupported("geht hier nicht".into()));
        }
        self.pasted.lock().unwrap().push(text.into());
        Ok(())
    }
}

impl AsrEngine for World {
    fn name(&self) -> String {
        "test".into()
    }
    fn languages(&self) -> LanguageSelection {
        LanguageSelection::parse(&self.languages.lock().unwrap())
    }
    fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
        if samples.iter().all(|s| *s == 0.0) {
            return Ok(String::new()); // Aufwärmen
        }
        if self.asr_broken.load(SeqCst) {
            return Err(AsrError::Decode("kaputt".into()));
        }
        Ok(self.said.lock().unwrap().clone())
    }
}

impl Transport for World {
    fn post(&self, _: &Target, _: &[SocketAddr], _: &[(String, String)], body: &[u8]) -> Result<u16, String> {
        self.sent.lock().unwrap().push(String::from_utf8_lossy(body).into());
        Ok(200)
    }
}

impl World {
    fn desktop(&self) -> ScriptedRunner {
        let w = self.clone();
        ScriptedRunner::new(&["hyprctl"], move |c| {
            Ok(CmdOutput::ok(&match c.args[0].as_str() {
                "activewindow" => w.app.lock().unwrap().map_or("{}".into(), |a| json!({"address": "0x1", "class": a}).to_string()),
                "locked" => json!({"locked": w.locked.load(SeqCst)}).to_string(),
                _ => "ok".into(),
            }))
        })
    }

    /// Liefert sofort eine halbe Sekunde Ton und danach laufend mehr, bis jemand stoppt
    fn microphone(&self) -> impl Fn(tell_core::platform::linux::OnBlock) -> Result<Started, String> + Send + Sync {
        let w = self.clone();
        move |mut on_block| {
            assert_eq!(w.open.fetch_add(1, SeqCst), 0, "nie zwei offene Mikrofone");
            w.starts.fetch_add(1, SeqCst);
            let (stop, dies) = (Arc::new(AtomicBool::new(false)), w.mic_dies.load(SeqCst));
            let stopped = stop.clone();
            let t = std::thread::spawn(move || {
                on_block(&[2000; 8000]);
                if dies {
                    on_block(&[]);
                }
                while !dies && !stopped.load(SeqCst) {
                    std::thread::sleep(Duration::from_millis(20));
                    on_block(&[2000; 320]);
                }
            });
            let open = w.open.clone();
            let stop: StopCapture = Box::new(move || {
                stop.store(true, SeqCst);
                let r = t.join().map_err(|_| "weg".to_string());
                open.fetch_sub(1, SeqCst);
                r
            });
            Ok(Started { stop, pre_roll: 0 })
        }
    }

    fn mic_closed(&self) -> bool {
        self.open.load(SeqCst) == 0
    }
}

struct Run {
    home: tempfile::TempDir,
    _runtime: tempfile::TempDir,
    socket: PathBuf,
    world: World,
    stopper: Stopper,
    thread: JoinHandle<Result<End, DaemonError>>,
    keys: Option<Sender<HotkeyEvent>>,
}

fn home_with(access: &str, config: Value) -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let home = tempfile::tempdir().unwrap();
    let write = |name: &str, body: &str| std::fs::write(home.path().join(name), body).unwrap();
    write("mcp-access.json", access);
    write("config.json", &config.to_string());
    write("device-id", "00000000-0000-4000-8000-000000000001"); // Kennung der Installation, sonst legt der erste Zugriff sie an
    write("webhooks.json", &json!({"schema": 1, "endpoints": [{"id": "ep-1", "url": "http://127.0.0.1:9/hook", "events": ["dictation.created"],
        "payload_mode": "inline", "enabled": true, "secret_ref": "tell.webhook.ep-1"}]}).to_string());
    let secret = home.path().join(tell_core::webhooks::SECRETS_DIR).join("tell.webhook.ep-1");
    std::fs::create_dir_all(secret.parent().unwrap()).unwrap();
    std::fs::write(&secret, [b'x'; 32]).unwrap();
    std::fs::set_permissions(&secret, std::fs::Permissions::from_mode(0o600)).unwrap();
    home
}

fn run(home: tempfile::TempDir, limit: Duration) -> Run {
    let runtime = tempfile::tempdir().unwrap();
    let (socket, world) = (runtime.path().join("run/tell.sock"), World::default());
    let (hints, engine) = (world.hints.clone(), world.clone());
    let d = Daemon::bind(&socket, Services {
        recordings: recordings(home.path()),
        load_engine: Box::new(move || Ok(Arc::new(engine))),
        capture: Box::new(world.microphone()),
        post: Box::new(|_| panic!("die Regeln ersetzen das")),
        injector: Box::new(world.clone()),
        notify: Box::new(move |m| hints.lock().unwrap().push(m.into())),
        patience: PATIENT,
    })
    .unwrap();
    let rules = dictation_rules(home.path(), HotkeyBackend::Hyprland, Arc::new(world.desktop()));
    assert_eq!((rules.max_recording, MAX_RECORDING), (MAX_RECORDING, Duration::from_secs(1200)), "im Betrieb gelten 20 Minuten");
    let warm_closes = world.warm_closes.clone();
    d.set_rules(Rules { max_recording: limit, close_mic: Some(Box::new(move || { warm_closes.fetch_add(1, SeqCst); })), ..rules });
    let (w, root) = (world.clone(), home.path().to_path_buf());
    d.set_dictation_hook(Box::new(move |id, text| {
        w.hooked.lock().unwrap().push(id.into());
        dictation_created_with(&root, &recordings(&root), id, text, Arc::new(w.clone()), vec![0]);
    }));
    let (keys, events) = std::sync::mpsc::channel();
    d.follow(events);
    let r = Run { home, _runtime: runtime, stopper: d.stopper(), socket, world, thread: std::thread::spawn(move || d.run()), keys: Some(keys) };
    eventually("Modell bereit", || r.ask("status")["model"] == "ready");
    r
}

fn recordings(home: &Path) -> PathBuf {
    home.join("data/recordings")
}

impl Run {
    fn ask(&self, cmd: &str) -> Value {
        request(&self.socket, cmd).unwrap()
    }
    fn key(&self, pressed: bool) {
        self.keys.as_ref().unwrap().send(HotkeyEvent { trigger: TriggerId::Primary, pressed, cancelled: false }).unwrap();
    }
    fn focus(&self, app: Option<&'static str>) {
        *self.world.app.lock().unwrap() = app;
    }
    fn say(&self, text: &str) {
        *self.world.said.lock().unwrap() = text.into();
    }
    fn configure(&self, config: Value) {
        std::fs::write(self.home.path().join("config.json"), config.to_string()).unwrap();
    }
    fn pasted(&self) -> Vec<String> {
        self.world.pasted.lock().unwrap().clone()
    }
    fn hinted(&self, what: &str) -> bool {
        self.world.hints.lock().unwrap().iter().any(|h| h.contains(what))
    }
    /// Gespeicherte Texte, ohne Rohfassungen
    fn texts(&self) -> Vec<String> {
        files(&recordings(self.home.path())).0.into_iter().filter(|(n, _)| n.ends_with(".txt") && !n.ends_with(".raw.txt")).map(|(_, b)| String::from_utf8(b).unwrap()).collect()
    }
    fn agent_sees(&self) -> Vec<String> {
        agent_sees(self.home.path())
    }
    fn idle(&self) {
        eventually("Mikrofon zu und nichts mehr in Arbeit", || self.world.mic_closed() && self.ask("status")["state"] == "idle");
    }
    fn end(self) -> tempfile::TempDir {
        self.stopper.stop();
        self.thread.join().unwrap().unwrap();
        self.home
    }
}

fn agent_sees(home: &Path) -> Vec<String> {
    let v = history::search(home, &recordings(home), "", &TimeRange::default(), 200);
    assert_eq!(v["enabled"], true);
    let mut texts: Vec<String> = v["dictations"].as_array().unwrap().iter().map(|d| d["text"].as_str().unwrap().to_string()).collect();
    texts.sort();
    texts
}

#[derive(Default, PartialEq)]
struct Files(BTreeMap<String, Vec<u8>>);

/// Fehlermeldungen nennen Namen und Größen, keine Inhalte
impl std::fmt::Debug for Files {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.debug_map().entries(self.0.iter().map(|(n, b)| (n, b.len()))).finish()
    }
}

/// Alle Dateien unterhalb, mit Inhalt
fn files(dir: &Path) -> Files {
    let mut all = Files::default();
    for e in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        if e.path().is_dir() {
            all.0.extend(files(&e.path()).0.into_iter().map(|(n, b)| (format!("{name}/{n}"), b)));
        } else {
            all.0.insert(name, std::fs::read(e.path()).unwrap_or_default());
        }
    }
    all
}

/// Abläufe je Seed gleichzeitig: sie warten fast nur
fn each_seed(seeds: std::ops::Range<u64>, check: impl Fn(u64) + Sync) {
    std::thread::scope(|s| {
        for t in seeds.map(|seed| (seed, s.spawn({ let check = &check; move || check(seed) }))).collect::<Vec<_>>() {
            assert!(t.1.join().is_ok(), "seed={}", t.0);
        }
    });
}

// MARK: 1. Ziel-App

#[test]
fn protected_and_unknown_apps_never_reach_agents_or_webhooks() {
    each_seed(1..9, |seed| {
        let mut rng = Rng::new(seed);
        // vier Paare aus „Schutz gesetzt“ und „Ausschluss gesetzt“, jedes zweimal
        let (protects, excludes) = (seed % 2 == 0, seed / 2 % 2 == 0);
        let r = run(
            home_with(
                &json!({"dictations": true, "protectedApps": if protects { vec!["KeePassXC"] } else { vec![] }}).to_string(),
                json!({"excluded-apps": if excludes { "signal" } else { "" }}),
            ),
            PATIENT,
        );
        let blocked = |app: Option<&str>| excludes && app == Some(EXCLUDED);
        let guarded = |app: Option<&str>| match app {
            None => protects || excludes,
            Some(a) => (protects && a == PROTECTED) || blocked(app),
        };
        let (mut public, mut kept, mut pasted) = (vec![], vec![], vec![]);
        // zuletzt immer ein normales Diktat: dessen Webhook kommt nach allen anderen
        for step in 0..9 {
            let apps = [Some(NORMAL), Some(PROTECTED), Some(EXCLUDED), None];
            let at_start = if step == 8 { Some(NORMAL) } else { rng.pick(&apps) };
            let at_release = if step == 8 || rng.below(3) > 0 { at_start } else { rng.pick(&apps) };
            let (text, ctx) = (format!("Satz {seed} Nummer {step}"), format!("seed={seed} step={step} {at_start:?} -> {at_release:?}"));
            r.say(&text);
            r.focus(at_start);
            let (before, mics) = (files(&recordings(r.home.path())), r.world.starts.load(SeqCst));
            let started = r.ask("start");
            if blocked(at_start) {
                assert_eq!(started["error"]["code"], "excluded_app", "{ctx}");
                assert_eq!(r.ask("stop")["error"]["code"], "not_recording", "{ctx}");
                assert_eq!(files(&recordings(r.home.path())), before, "{ctx}: keine Datei");
                assert_eq!(r.world.starts.load(SeqCst), mics, "{ctx}: Mikrofon bleibt zu");
                continue;
            }
            assert_eq!(started["ok"], true, "{ctx}: {started}");
            r.focus(at_release);
            let v = r.ask("stop");
            assert_eq!(v["text"], text, "{ctx}: {v}");
            kept.push(text.clone());
            if !blocked(at_release) {
                pasted.push(text.clone());
            }
            let private = guarded(at_start) || guarded(at_release);
            if !private {
                public.push(text);
            }
            let id = std::fs::read_dir(recordings(r.home.path())).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string())
                .find(|n| n.ends_with(".meta.json") && !before.0.contains_key(n)).unwrap_or_else(|| panic!("{ctx}: Meta-Daten fehlen"));
            let meta = history::read_meta(&recordings(r.home.path()), id.trim_end_matches(".meta.json"));
            assert_eq!((meta.app.as_deref(), meta.private), (at_start, private), "{ctx}");
        }
        public.sort();
        assert_eq!(r.agent_sees(), public, "seed={seed}: Verlauf für Agents");
        eventually("Webhooks da", || r.world.sent.lock().unwrap().len() >= public.len());
        let hook = |sent: &str| serde_json::from_str::<Value>(sent).unwrap()["data"]["text"].as_str().unwrap().to_string();
        let mut sent: Vec<String> = r.world.sent.lock().unwrap().iter().map(|b| hook(b)).collect();
        sent.sort();
        assert_eq!(sent, public, "seed={seed}: Webhooks");
        assert_eq!(r.world.hooked.lock().unwrap().len(), public.len(), "seed={seed}");
        // verloren geht dabei nichts: jeder Text liegt lokal, eingefügt wird überall außer in ausgeschlossenen Apps
        let mut texts = r.texts();
        texts.sort();
        kept.sort();
        assert_eq!(texts, kept, "seed={seed}");
        assert_eq!(r.pasted(), pasted, "seed={seed}");
        r.end();
    });
}

#[test]
fn protection_survives_a_crash_and_unreadable_or_later_changed_permissions() {
    // Freigaben kaputt: niemand weiß, was geschützt ist
    let r = run(home_with("kaputt", json!({})), PATIENT);
    r.focus(Some(NORMAL));
    r.say("während der Panne");
    r.ask("start");
    // Absturz mitten in der Aufnahme: genau dieser Stand der Platte
    eventually("Ton auf der Platte", || files(&recordings(r.home.path())).0.iter().any(|(n, b)| n.ends_with(".wav.part") && b.len() > 16_000));
    let crashed = home_with(r#"{"dictations": true}"#, json!({}));
    std::fs::create_dir_all(recordings(crashed.path())).unwrap();
    for (name, bytes) in files(&recordings(r.home.path())).0 {
        std::fs::write(recordings(crashed.path()).join(name), bytes).unwrap();
    }
    assert_eq!(r.ask("stop")["text"], "während der Panne");
    assert!(r.world.hooked.lock().unwrap().is_empty());
    let home = r.end();
    std::fs::write(home.path().join("mcp-access.json"), r#"{"dictations": true}"#).unwrap();
    assert!(agent_sees(home.path()).is_empty(), "bleibt geschützt, auch wenn die Freigaben wieder lesbar sind");

    // Der nächste Dienst holt die Aufnahme nach dem Absturz selbst nach: Text da, Schutz auch
    let runtime = tempfile::tempdir().unwrap();
    let world = World::default();
    *world.said.lock().unwrap() = "nachgeholt".into();
    let engine = world.clone();
    let d = Daemon::bind(&runtime.path().join("run/tell.sock"), Services {
        recordings: recordings(crashed.path()),
        load_engine: Box::new(move || Ok(Arc::new(engine))),
        capture: Box::new(world.microphone()),
        post: Box::new(str::to_string),
        injector: Box::new(world.clone()),
        notify: Box::new(|_| ()),
        patience: PATIENT,
    })
    .unwrap();
    let texts = || files(&recordings(crashed.path())).0.into_iter().filter(|(n, b)| n.ends_with(".txt") && b == b"nachgeholt").count();
    eventually("nachgeholt", || texts() > 0);
    drop(d);
    assert!(agent_sees(crashed.path()).is_empty(), "gerettet, aber weiter geschützt");

    // Ohne Schutz und ohne bekannte App diktiert: danach gesetzte `protectedApps` gelten auch dafür
    let r = run(home_with(r#"{"dictations": true}"#, json!({})), PATIENT);
    r.say("App unbekannt");
    r.ask("start");
    r.ask("stop");
    assert_eq!(r.agent_sees(), ["App unbekannt"]);
    std::fs::write(r.home.path().join("mcp-access.json"), r#"{"dictations": true, "protectedApps": ["KeePassXC"]}"#).unwrap();
    assert!(r.agent_sees().is_empty());
    r.end();
}

// MARK: 2. Inkognito

#[test]
fn incognito_reports_foreign_script_without_leaving_a_trace() {
    let r = run(home_with(r#"{"dictations": true}"#, json!({"incognito": true})), PATIENT);
    let before = files(r.home.path());
    *r.world.languages.lock().unwrap() = "de,en".into();
    r.say("何でしょう");
    assert_eq!(r.ask("start")["ok"], true);
    let v = r.ask("stop");
    assert_eq!(v["error"]["code"], "not_understood", "{v}");
    r.idle();
    assert_eq!(files(r.home.path()), before);
    assert!(r.pasted().is_empty());
    r.end();
}

#[test]
fn incognito_leaves_no_file_and_no_webhook_however_it_ends() {
    each_seed(1..9, |seed| {
        let mut rng = Rng::new(seed);
        let r = run(home_with(r#"{"dictations": true}"#, json!({"incognito": true, "activation-mode": "hold"})), Duration::from_millis(3000));
        let before = files(r.home.path());
        let mut pasted = vec![];
        for step in 0..8 {
            let (text, way) = (format!("Geheim {seed} {step}"), (rng.below(8) + step) % 8);
            let ctx = format!("seed={seed} step={step} way={way}");
            r.say(&text);
            r.focus(rng.pick(&[Some(NORMAL), Some(PROTECTED), None]));
            r.world.refuse_paste.store(way == 1, SeqCst);
            r.world.asr_broken.store(way == 2, SeqCst);
            r.world.mic_dies.store(way == 3, SeqCst);
            let started = r.world.starts.load(SeqCst);
            if way == 4 || way == 5 {
                r.key(true);
                eventually("Aufnahme per Taste", || r.world.starts.load(SeqCst) > started);
            } else {
                assert_eq!(r.ask("start")["ok"], true, "{ctx}");
            }
            assert_eq!(files(r.home.path()), before, "{ctx}: schon während der Aufnahme keine Datei");
            match way {
                // Taste losgelassen
                4 => r.key(false),
                // Loslassen verloren (5), Mikrofon weg (3), Zeitgrenze (6): endet von selbst
                3 | 5 | 6 => r.idle(),
                _ => {
                    let v = r.ask("stop");
                    assert_eq!(v["error"]["code"].as_str(), [None, Some("not_pasted"), Some("transcribe_failed")].get(way).copied().flatten(), "{ctx}: {v}");
                    assert!(v.get("id").is_none(), "{ctx}: {v}");
                }
            }
            r.idle();
            if way == 5 {
                r.key(false);
            }
            if matches!(way, 1 | 3 | 5 | 6) {
                // nicht eingefügt, aber bis zum nächsten Diktat aus dem Arbeitsspeicher zu holen
                r.world.refuse_paste.store(false, SeqCst);
                assert_eq!(r.ask("insert_last")["text"], text, "{ctx}");
                assert_eq!(r.ask("insert_last")["error"]["code"], "nothing_saved", "{ctx}: danach ist er weg");
            }
            if way != 2 {
                pasted.push(text);
            }
            eventually("Text eingefügt", || r.pasted().len() == pasted.len());
            assert_eq!(files(r.home.path()), before, "{ctx}: 0 Byte auf der Platte");
        }
        assert_eq!(r.pasted(), pasted, "seed={seed}");
        // Gegenprobe im selben Lauf: ohne Inkognito wird sofort wieder gespeichert, und nur das kommt je am Webhook an
        for broken in [&r.world.asr_broken, &r.world.mic_dies] {
            broken.store(false, SeqCst);
        }
        r.configure(json!({}));
        r.focus(Some(NORMAL));
        r.say("offen");
        r.ask("start");
        r.ask("stop");
        eventually("Webhook da", || !r.world.sent.lock().unwrap().is_empty());
        assert_eq!((r.world.hooked.lock().unwrap().len(), r.world.sent.lock().unwrap().len()), (1, 1), "seed={seed}");
        assert_eq!(r.agent_sees(), ["offen"], "seed={seed}");
        r.end();
    });
}

// MARK: 3. Taste und Mikrofon

#[test]
fn every_recording_ends_by_itself_and_keeps_its_text() {
    each_seed(1..19, |seed| {
        let mut rng = Rng::new(seed);
        let mode = ["auto", "toggle", "hold"][seed as usize % 3];
        let r = run(home_with(r#"{"dictations": true}"#, json!({"activation-mode": mode})), Duration::from_millis(1300));
        r.focus(Some(NORMAL));
        r.say("bleibt erhalten");
        let mut log = vec![];
        for _ in 0..14 {
            let op = rng.pick(&["press", "press", "release", "wait", "long", "lock", "unlock", "stop", "start"]);
            log.push(op);
            match op {
                "press" => r.key(true),
                "release" => r.key(false),
                "wait" => std::thread::sleep(Duration::from_millis(60)),
                "long" => std::thread::sleep(Duration::from_millis(700)),
                "lock" => r.world.locked.store(true, SeqCst),
                "unlock" => r.world.locked.store(false, SeqCst),
                cmd => {
                    r.ask(cmd);
                }
            }
        }
        // Ab hier kommt nichts mehr, auch kein Loslassen. Das Mikrofon muss trotzdem zugehen.
        let quiet = Instant::now();
        r.idle();
        assert!(quiet.elapsed() < Duration::from_secs(15), "seed={seed} {mode} {log:?}: erst nach {:?}", quiet.elapsed());
        let starts = r.world.starts.load(SeqCst);
        eventually("jede Aufnahme hat ihren Text", || r.texts().len() == starts);
        assert!(r.texts().iter().all(|t| t == "bleibt erhalten"), "seed={seed} {mode} {log:?}");
        let open = RecordingStore::new(recordings(r.home.path())).pending();
        assert!(open.iter().all(|p| p.text.is_some() && p.seconds >= 0.5), "seed={seed} {mode} {log:?}");
        assert_eq!(open.len() + r.pasted().len(), starts, "seed={seed} {mode} {log:?}: eingefügt oder offen, nichts dazwischen");

        // Danach geht die Taste wieder wie am Anfang (Pause: sonst zählte der Druck als Wiederholung des verlorenen)
        r.world.locked.store(false, SeqCst);
        std::thread::sleep(Duration::from_millis(1100));
        r.key(true);
        eventually("nächster Druck nimmt auf", || r.world.starts.load(SeqCst) == starts + 1);
        r.idle();
        r.end();
    });
}

/// Hält die Taste, verliert ihr Loslassen und wartet auf `then`
fn lost_release(mode: &str, limit: Duration, then: impl FnOnce(&mut Run)) -> Run {
    let mut r = run(home_with(r#"{"dictations": true}"#, json!({"activation-mode": mode})), limit);
    r.focus(Some(NORMAL));
    r.say("nicht verloren");
    r.key(true);
    eventually("Aufnahme läuft", || !r.world.mic_closed());
    then(&mut r);
    r.idle();
    eventually("Text gesichert", || r.texts() == ["nicht verloren"]);
    r
}

#[test]
fn a_lost_release_ends_at_the_limit_the_lock_screen_the_next_press_or_a_dead_source() {
    let far = Duration::from_secs(600);
    std::thread::scope(|s| {
        for mode in ["auto", "toggle", "hold"] {
            s.spawn(move || {
                let r = lost_release(mode, Duration::from_millis(1200), |_| ());
                assert!(r.hinted("Höchstdauer"), "{mode}");
                assert!(r.pasted().is_empty(), "{mode}: niemand hat losgelassen, also nichts in irgendein Fenster tippen");
                assert_eq!(r.ask("insert_last")["text"], "nicht verloren", "{mode}");
                r.end();
            });
        }
        for mode in ["auto", "hold"] {
            s.spawn(move || {
                let r = lost_release(mode, far, |r| r.world.locked.store(true, SeqCst));
                assert!(r.hinted("gesperrt") && r.pasted().is_empty(), "{mode}");
                r.end();
            });
            s.spawn(move || {
                let r = lost_release(mode, far, |r| {
                    std::thread::sleep(Duration::from_millis(1100));
                    r.key(true);
                });
                assert_eq!(r.world.starts.load(SeqCst), 1, "{mode}: der zweite Druck beendet, er beginnt nichts Neues");
                r.end();
            });
            s.spawn(move || {
                lost_release(mode, far, |r| drop(r.keys.take())).end();
            });
        }
    });
}

#[test]
fn activation_mode_from_the_settings_applies_from_the_next_press() {
    let r = run(home_with(r#"{"dictations": true}"#, json!({})), Duration::from_secs(600));
    r.focus(Some(NORMAL));
    let recording = |n: usize| eventually("Aufnahme läuft", || r.world.starts.load(SeqCst) == n && !r.world.mic_closed());
    let done = |text: &str| eventually("eingefügt", || r.world.mic_closed() && r.pasted().last().is_some_and(|t| t == text));
    // Voreinstellung `auto`: antippen rastet ein, nochmal antippen beendet
    r.say("angetippt");
    r.key(true);
    r.key(false);
    recording(1);
    std::thread::sleep(Duration::from_millis(500));
    assert!(!r.world.mic_closed(), "nach dem Antippen läuft die Aufnahme weiter");
    r.key(true);
    r.key(false);
    done("angetippt");
    // `auto`, gehalten: Loslassen beendet
    r.say("gehalten");
    r.key(true);
    recording(2);
    std::thread::sleep(Duration::from_millis(500));
    r.key(false);
    done("gehalten");
    // `hold`: auch kurzes Antippen endet mit dem Loslassen
    r.configure(json!({"activation-mode": "hold"}));
    r.say("kurz");
    r.key(true);
    r.key(false);
    done("kurz");
    // `toggle`: langes Halten beendet nichts. `tell dictate stop` beendet, der nächste Druck beginnt neu statt ins Leere zu gehen.
    r.configure(json!({"activation-mode": "toggle"}));
    r.say("umgeschaltet");
    r.key(true);
    recording(4);
    std::thread::sleep(Duration::from_millis(500));
    r.key(false);
    std::thread::sleep(Duration::from_millis(100));
    assert!(!r.world.mic_closed());
    r.ask("stop");
    done("umgeschaltet");
    r.say("danach");
    r.key(true);
    r.key(false);
    recording(5);
    r.key(true);
    done("danach");
    r.end();
}

// MARK: 4. Einstellungen

const SPOKEN: &str = "Ähm, wir treffen uns um 14 Uhr, äh nein, um 15 Uhr.";

fn dictate(r: &Run, config: Value, app: &'static str) -> String {
    r.configure(config);
    r.focus(Some(app));
    r.say(SPOKEN);
    r.ask("start");
    let v = r.ask("stop");
    let text = v["text"].as_str().unwrap_or_else(|| panic!("{v}")).to_string();
    assert_eq!(r.pasted().last(), Some(&text), "eingefügt wird derselbe Text");
    text
}

#[test]
fn style_self_correction_and_app_form_change_the_pasted_text() {
    let r = run(home_with(r#"{"dictations": true}"#, json!({})), PATIENT);
    assert_eq!(dictate(&r, json!({"style": "raw"}), NORMAL), SPOKEN);
    let corrected = dictate(&r, json!({}), NORMAL);
    assert!(corrected.contains("15 Uhr") && !corrected.contains("14 Uhr") && !corrected.contains("Ähm"), "{corrected}");
    let uncorrected = dictate(&r, json!({"self-correction": false}), NORMAL);
    assert!(uncorrected.contains("14 Uhr") && uncorrected.contains("15 Uhr") && !uncorrected.contains("Ähm"), "{uncorrected}");
    let light = dictate(&r, json!({"style": "light"}), NORMAL);
    assert!(light.contains("Ähm") && light.contains("14 Uhr"), "{light}");
    // Form der Ziel-App: Chat und Konsole ohne Schlusspunkt, abschaltbar
    for app in ["Slack", "com.slack.Slack", "org.wezfurlong.wezterm"] {
        assert!(corrected.ends_with('.') && !dictate(&r, json!({}), app).ends_with('.'), "{app}");
        assert_eq!(dictate(&r, json!({"chameleon": false}), app), corrected, "{app}");
    }
    r.end();
}

#[test]
fn any_mix_of_settings_matches_the_shared_pipeline() {
    each_seed(1..5, |seed| {
        let mut rng = Rng::new(seed);
        let r = run(home_with(r#"{"dictations": true}"#, json!({})), PATIENT);
        for step in 0..12 {
            let (style, self_correction, chameleon) = (rng.pick(&["auto", "light", "raw"]), rng.below(2) == 0, rng.below(2) == 0);
            let (app, form) = rng.pick(&[(NORMAL, StyleProfile::Standard), ("Slack", StyleProfile::Chat), ("foot", StyleProfile::Terminal), ("Thunderbird", StyleProfile::Mail)]);
            let form = if chameleon { form } else { StyleProfile::Standard };
            let want = finish_with(SPOKEN, &Default::default(), &[], &[], &|t: &str| t.to_string(),
                                   &FinishOptions { style: PostprocessStyle::parse(style), self_correction, form, fillers: vec![] }).text;
            let got = dictate(&r, json!({"style": style, "self-correction": self_correction, "chameleon": chameleon}), app);
            assert_eq!(got, want, "seed={seed} step={step} {style} {self_correction} {chameleon} {app}");
        }
        r.end();
    });
}

// MARK: 5. Regressionstests (X11-Abbruch, Bildschirmsperre, Fail-Closed-Zielwechsel, WarmMic)

#[test]
fn key_source_disconnect_ends_held_and_latched_recordings() {
    let far = Duration::from_secs(600);
    std::thread::scope(|s| {
        // 1. Auto: kurz angetippt (<300 ms) und eingerastet, danach bricht die Tastenquelle ab
        s.spawn(move || {
            let mut r = run(home_with(r#"{"dictations": true}"#, json!({"activation-mode": "auto"})), far);
            r.focus(Some(NORMAL));
            r.say("eingerastet weg");
            r.key(true);
            r.key(false);
            eventually("Aufnahme eingerastet", || !r.world.mic_closed());
            drop(r.keys.take());
            r.idle();
            eventually("Text gesichert", || r.texts() == ["eingerastet weg"]);
            assert!(r.pasted().is_empty(), "nach Quellenabbruch nicht blind einfügen");
            r.end();
        });
        // 2. Toggle: umgeschaltet, danach bricht die Tastenquelle ab
        s.spawn(move || {
            let mut r = run(home_with(r#"{"dictations": true}"#, json!({"activation-mode": "toggle"})), far);
            r.focus(Some(NORMAL));
            r.say("toggle weg");
            r.key(true);
            r.key(false);
            eventually("Toggle-Aufnahme läuft", || !r.world.mic_closed());
            drop(r.keys.take());
            r.idle();
            eventually("Text gesichert", || r.texts() == ["toggle weg"]);
            assert!(r.pasted().is_empty());
            r.end();
        });
    });
}

#[test]
fn screen_lock_stops_latched_toggle_and_closes_warm_mic() {
    let far = Duration::from_secs(600);
    std::thread::scope(|s| {
        for mode in ["auto", "toggle"] {
            s.spawn(move || {
                let r = run(home_with(r#"{"dictations": true}"#, json!({"activation-mode": mode})), far);
                r.focus(Some(NORMAL));
                r.say("hinter sperre");
                r.key(true);
                r.key(false);
                eventually("eingerastete Aufnahme läuft", || !r.world.mic_closed());
                r.world.locked.store(true, SeqCst);
                r.idle();
                eventually("Text gesichert", || r.texts() == ["hinter sperre"]);
                assert!(r.hinted("gesperrt") && r.pasted().is_empty(), "{mode}");
                assert!(r.world.warm_closes.load(SeqCst) >= 1, "{mode}: warmes Mikrofon muss sofort geschlossen werden");
                r.end();
            });
        }
        // Echtes WarmMic mit 10-Minuten-Vorpuffer schließt bei Bildschirmsperre sofort statt warm zu bleiben
        s.spawn(move || {
            use tell_core::platform::linux::{CaptureCommand, MicChoice, MicSettings, WarmMic};
            let locked = Arc::new(AtomicBool::new(false));
            let locked_check = locked.clone();
            let mic = WarmMic::new(
                |_| Ok(MicChoice {
                    cmd: CaptureCommand { program: "sh".into(), args: vec!["-c".into(), "while true; do printf '\\0\\0\\0\\0\\0\\0\\0\\0'; sleep 0.02; done".into()] },
                    bluetooth: false,
                }),
                || MicSettings { key: "test".into(), pre_roll_ms: 500 },
                Duration::from_secs(600),
            )
            .with_screen_locked(move || locked_check.load(SeqCst));
            // 1. Direkter Schluss per close_warm()
            let (stop, _) = mic.start(Box::new(|_| {})).unwrap();
            stop().unwrap();
            assert!(mic.is_open(), "Vorpuffer hält Mikrofon nach normalem Stopp warm");
            mic.close_warm();
            assert!(!mic.is_open(), "close_warm schließt das physische Mikrofon sofort");
            // 2. Timer schließt ein im Leerlauf warmes Mikrofon, sobald der Bildschirm gesperrt wird
            let (stop, _) = mic.start(Box::new(|_| {})).unwrap();
            stop().unwrap();
            assert!(mic.is_open());
            locked.store(true, SeqCst);
            eventually("WarmMic schließt bei Bildschirmsperre", || !mic.is_open());
        });
    });
}

#[test]
fn target_switch_is_fail_closed_when_meta_cannot_be_written_and_in_incognito() {
    // 1. Fail-closed ab Aufnahmestart: Meta-Datei trägt `private: true`, bis Zielprüfung beim Loslassen freigibt.
    //    Ein Absturz / fehlgeschlagenes finish() vor dem Loslassen bleibt für Recovery dauerhaft geschützt; beim Zielwechsel
    //    zu einer geschützten App bleibt der Text lokal erhalten, ohne Agents oder Webhooks zu erreichen.
    let r = run(home_with(r#"{"dictations": true, "protectedApps": ["KeePassXC"]}"#, json!({})), PATIENT);
    r.focus(Some(NORMAL));
    r.say("geheim nach wechsel");
    assert_eq!(r.ask("start")["ok"], true);
    let rec_dir = recordings(r.home.path());
    eventually("Ton auf der Platte", || files(&rec_dir).0.iter().any(|(n, b)| n.ends_with(".wav.part") && b.len() > 16_000));
    let meta_name = std::fs::read_dir(&rec_dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string())
        .find(|n| n.ends_with(".meta.json")).expect("Meta-Datei vom Start");
    let rec_id = meta_name.trim_end_matches(".meta.json").to_string();
    assert!(history::read_meta(&rec_dir, &rec_id).private, "laufende Aufnahme startet immer fail-closed als privat");

    // Absturz-Schnappschuss vor Zielprüfung: Recovery holt lokal nach, gibt aber nichts an Agents frei
    let crashed = home_with(r#"{"dictations": true, "protectedApps": ["KeePassXC"]}"#, json!({}));
    std::fs::create_dir_all(recordings(crashed.path())).unwrap();
    for (name, bytes) in files(&rec_dir).0 {
        std::fs::write(recordings(crashed.path()).join(name), bytes).unwrap();
    }
    let store = RecordingStore::new(recordings(crashed.path()));
    let recovered = store.catch_up(&r.world, &str::to_string, true, None);
    assert_eq!(recovered.len(), 1);
    assert_eq!(recovered[0].text.as_deref(), Some("geheim nach wechsel"));
    assert!(agent_sees(crashed.path()).is_empty(), "abgebrochene/unverifizierte Aufnahme nie öffentlich");

    // Zielwechsel auf geschützte App beim Loslassen: bleibt privat, ohne Datenverlust
    r.focus(Some(PROTECTED));
    let v = r.ask("stop");
    assert_eq!(v["text"], "geheim nach wechsel", "{v}");
    assert!(history::read_meta(&rec_dir, &rec_id).private, "Meta bleibt privat");
    assert!(r.agent_sees().is_empty(), "Agents sehen nichts");
    assert!(r.world.hooked.lock().unwrap().is_empty(), "kein Webhook");
    r.end();

    // 2. Inkognito prüft beim Loslassen ebenfalls `excluded-apps` und fügt dort nicht ein
    let r = run(home_with(r#"{"dictations": true}"#, json!({"incognito": true, "excluded-apps": "signal"})), PATIENT);
    let before = files(r.home.path());
    r.focus(Some(NORMAL));
    r.say("nicht in signal");
    assert_eq!(r.ask("start")["ok"], true);
    r.focus(Some(EXCLUDED));
    let v = r.ask("stop");
    assert_eq!(v["error"]["code"], "not_pasted", "{v}");
    assert!(r.pasted().is_empty(), "Inkognito darf nicht in excluded-apps einfügen");
    assert_eq!(files(r.home.path()), before, "0 Byte auf Platte");
    assert_eq!(r.ask("insert_last")["text"], "nicht in signal", "Text bleibt im Arbeitsspeicher abrufbar");
    r.end();
}
