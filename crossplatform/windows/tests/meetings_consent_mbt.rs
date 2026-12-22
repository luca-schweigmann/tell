//! Modellbasierter Test für Einwilligung, „Nur Text“, Live-Titel und Spurwarnungen der Meetings.
//!
//! Getrieben werden die echten HTTP-Routen von `MeetingsExtension` mit einer echten `MeetingSession`
//! (echte Ablage im Temp-Ordner, echte Live-Erkennung im Worker-Thread). Synthetisch sind nur der Ton,
//! die Erkennung (feste Sätze) und die Uhr (`use_manual_clock`). 120 Seeds × 80 Schritte, deterministisch.
//!
//! Invarianten nach jedem Schritt:
//!   I1  Ohne gültige Einwilligung, Modus und Speicherort: HTTP 400, kein Launcher-Aufruf, kein neues Meeting.
//!   I2  Ein Meeting im Modus „Nur Text (RAM)“ hat nie eine `.wav` (auch keine `.wav.part`) auf der Platte.
//!   I3  Ein Titel, der während der Aufnahme geändert wurde, überlebt den Stopp.
//!   I4  Das Mikrofon warnt genau dann, wenn es seit über 2 s keine Daten oder nur Stille (< -80 dBFS) liefert;
//!       der Call-Ton warnt nur, wenn er schon zu hören war und dann ausbleibt. Erholt sich die Spur, ist die Warnung weg.
//!
//! RED→GREEN-Mutationsbeweise: siehe PR-Beschreibung (jede Mutation lässt genau eine Invariante fallen).
//!
//! `browser_fixture` (ignoriert) ist der Server für `tests/ui_meetings_parity_e2e.mjs`.
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    fs,
    path::Path,
    sync::{
        atomic::{AtomicU64, AtomicU8, AtomicUsize, Ordering},
        Arc, Condvar, Mutex, PoisonError,
    },
    time::{Duration, Instant},
};
use tell_core::asr::{AsrEngine, AsrError, SharedEngine};
use tell_win::{
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    meetings::{ConsentChannel, Meeting, MeetingPrivacy, MeetingSession, MeetingStore, RecordingConsent, RecordingMode, Speaker},
    server::{App, Extension, Extensions, Platform, Server},
};

const SEEDS: u64 = 120;
const STEPS: usize = 80;
const RATE: usize = 16_000;
const ALERT_MS: u64 = 2_000;

/// SplitMix64: deterministisch, ohne Abhängigkeit
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len() as u64) as usize]
    }
}

/// Erkennung mit festen Sätzen, nummeriert, damit kein Satz als Echo gilt
struct Sentences(AtomicUsize);
impl AsrEngine for Sentences {
    fn name(&self) -> String {
        "synthetic".into()
    }
    fn transcribe(&self, pcm: &[f32], rate: u32) -> Result<String, AsrError> {
        assert_eq!(rate, 16_000);
        let n = self.0.fetch_add(1, Ordering::SeqCst);
        let lines = ["Wir gehen das Angebot durch", "Der Termin passt mir gut", "Ich schicke die Unterlagen heute", "Dann machen wir es so"];
        Ok(if pcm.iter().any(|x| x.abs() > 0.05) { format!("{} Nummer {n}", lines[n % lines.len()]) } else { String::new() })
    }
}

type Slot = Arc<Mutex<Option<MeetingSession>>>;

fn with<R>(slot: &Slot, f: impl FnOnce(&mut MeetingSession) -> R) -> Option<R> {
    slot.lock().unwrap_or_else(PoisonError::into_inner).as_mut().map(f)
}

/// Aktives Meeting: die Sitzung liegt im geteilten Slot, damit der Test (oder der Feeder) Ton nachschieben kann.
struct Handle {
    id: String,
    privacy: MeetingPrivacy,
    started: f64,
    slot: Slot,
    engine: SharedEngine,
}
impl ActiveMeetingHandle for Handle {
    fn id(&self) -> &str {
        &self.id
    }
    fn title(&self) -> &str {
        ""
    }
    fn started(&self) -> f64 {
        self.started
    }
    fn privacy(&self) -> MeetingPrivacy {
        self.privacy
    }
    fn levels(&self) -> (f32, f32, Option<String>) {
        with(&self.slot, |s| (s.mic_level, s.sys_level, None)).unwrap_or((0., 0., None))
    }
    fn mark(&mut self, text: String) -> Result<(), String> {
        with(&self.slot, |s| {
            let at = s.live().view().elapsed_sec;
            s.mark(at, text).map_err(|e| e.to_string())
        })
        .unwrap_or_else(|| Err("Sitzung beendet".into()))
    }
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
        let session = self.slot.lock().unwrap_or_else(PoisonError::into_inner).take().ok_or("Sitzung beendet")?;
        let meeting = session.finish_with_warning(Some(&self.engine), None).map_err(|e| e.to_string())?;
        Ok((meeting, None))
    }
}

/// Startet echte Sitzungen; `clock` = Some → Testuhr, None → Wanduhr (Browser-Fixture).
struct Launcher {
    calls: AtomicUsize,
    slot: Slot,
    clock: Option<Arc<AtomicU64>>,
    engine: SharedEngine,
}
impl MeetingLauncher for Launcher {
    fn start(&self, mut session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        if let Some(clock) = &self.clock {
            session.use_manual_clock(clock.clone());
        }
        let engine = self.engine.clone();
        session.set_engine_provider(Arc::new(move || Some(engine.clone())));
        let m = session.meeting();
        let handle = Handle { id: m.id.clone(), privacy: m.privacy, started: m.started, slot: self.slot.clone(), engine: self.engine.clone() };
        *self.slot.lock().unwrap_or_else(PoisonError::into_inner) = Some(session);
        Ok(Box::new(handle))
    }
}

fn speech(ms: u64, offset: usize) -> Vec<i16> {
    (0..ms as usize * RATE / 1000).map(|i| (((i + offset) as f32 * 0.07).sin() * 9000.) as i16).collect()
}

/// Alle Audiodateien unter `root` (rekursiv)
fn wavs(root: &Path) -> Vec<std::path::PathBuf> {
    let mut out = vec![];
    let Ok(dir) = fs::read_dir(root) else { return out };
    for entry in dir.flatten() {
        let p = entry.path();
        if p.is_dir() {
            out.extend(wavs(&p));
        } else if p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.contains(".wav")) {
            out.push(p);
        }
    }
    out
}

/// Modell einer Spur: wann zuletzt Daten, wann zuletzt Ton über -80 dBFS
#[derive(Clone, Copy)]
struct TrackModel {
    data: u64,
    sound: u64,
}
impl TrackModel {
    fn health(self, now: u64) -> &'static str {
        if now - self.data > ALERT_MS {
            "noData"
        } else if now - self.sound > ALERT_MS {
            "silent"
        } else {
            "ok"
        }
    }
}

struct Active {
    id: String,
    audio: bool,
    title: String,
    mic: TrackModel,
    sys: TrackModel,
    sys_heard: bool,
    offset: usize,
}

struct World {
    _dir: tempfile::TempDir,
    home: std::path::PathBuf,
    ext: MeetingsExtension,
    launcher: Arc<Launcher>,
    clock: Arc<AtomicU64>,
    active: Option<Active>,
    text_ids: HashSet<String>,
    titles: Vec<(String, String)>,
    meetings: usize,
}

impl World {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().to_path_buf();
        let clock = Arc::new(AtomicU64::new(1_000_000));
        let engine: SharedEngine = Arc::new(Sentences(AtomicUsize::new(0)));
        let launcher = Arc::new(Launcher { calls: AtomicUsize::new(0), slot: Arc::default(), clock: Some(clock.clone()), engine });
        let ext = MeetingsExtension::new(&home, launcher.clone());
        Self { _dir: dir, home, ext, launcher, clock, active: None, text_ids: HashSet::new(), titles: vec![], meetings: 0 }
    }
    fn call(&self, method: &str, path: &str, body: Value) -> Result<Value, (u16, String)> {
        self.ext.handle(method, path, &body).map_err(|e| (e.0, e.1))
    }
    fn now(&self) -> u64 {
        self.clock.load(Ordering::SeqCst)
    }
    fn advance(&self, ms: u64) {
        self.clock.fetch_add(ms, Ordering::SeqCst);
    }
    fn session<R>(&self, f: impl FnOnce(&mut MeetingSession) -> R) -> Option<R> {
        with(&self.launcher.slot, f)
    }
}

/// Startwünsche: gültige und jede Art fehlender oder erfundener Einwilligung
fn start_body(rng: &mut Rng) -> (Value, bool) {
    // Jeder zweite Wunsch ist gültig, die anderen variieren Modus, Speicherort und Einwilligung frei.
    let fair = rng.below(2) == 0;
    let mode = if fair { *rng.pick(&[Some("text"), Some("audio")]) } else { *rng.pick(&[Some("text"), Some("audio"), None, Some("wav"), Some("")]) };
    let privacy = if fair { *rng.pick(&[Some("local"), Some("standard")]) } else { *rng.pick(&[Some("local"), Some("standard"), None, Some("cloud"), Some("")]) };
    let consents = [
        Some(json!({"confirmed": true, "by": "verbal"})),
        Some(json!({"confirmed": true, "by": "chat"})),
        Some(json!({"confirmed": true, "by": "invitation"})),
        Some(json!({"confirmed": false, "by": "verbal"})),
        Some(json!({"confirmed": "true", "by": "verbal"})),
        Some(json!({"confirmed": true})),
        Some(json!({"confirmed": true, "by": "telepathie"})),
        Some(json!({"by": "verbal"})),
        Some(json!(true)),
        None,
    ];
    let consent = if fair { consents[rng.below(3) as usize].clone() } else { rng.pick(&consents).clone() };
    let valid = matches!(mode, Some("text" | "audio"))
        && matches!(privacy, Some("local" | "standard"))
        && consent.as_ref().is_some_and(|c| c["confirmed"] == json!(true) && matches!(c["by"].as_str(), Some("verbal" | "chat" | "invitation")));
    let mut body = json!({"title": format!("Call {}", rng.below(1000))});
    if let Some(m) = mode {
        body["mode"] = json!(m);
    }
    if let Some(p) = privacy {
        body["privacy"] = json!(p);
    }
    if let Some(c) = consent {
        body["consent"] = c;
    }
    (body, valid)
}

fn step(w: &mut World, rng: &mut Rng, trace: &mut Vec<String>) {
    let choice = rng.below(if w.active.is_some() { 100 } else { 30 });
    match choice {
        // Start (auch ungültig, auch während ein Meeting läuft)
        0..=11 => {
            let (body, valid) = start_body(rng);
            trace.push(format!("start {body} valid={valid}"));
            let calls = w.launcher.calls.load(Ordering::SeqCst);
            let before = fs::read_dir(w.home.join("data/meetings")).map(|d| d.count()).unwrap_or(0);
            match w.call("POST", "/api/meetings/start", body.clone()) {
                Ok(r) => {
                    assert!(valid, "I1: Start ohne gültige Einwilligung angenommen: {body}");
                    assert!(w.active.is_none(), "zweites Meeting parallel gestartet");
                    assert_eq!(w.launcher.calls.load(Ordering::SeqCst), calls + 1);
                    let id = r["active"]["id"].as_str().unwrap().to_string();
                    let audio = body["mode"] == "audio";
                    assert_eq!(r["active"]["mode"], body["mode"]);
                    if !audio {
                        w.text_ids.insert(id.clone());
                    }
                    let now = w.now();
                    w.meetings += 1;
                    w.active = Some(Active {
                        id,
                        audio,
                        title: body["title"].as_str().unwrap().into(),
                        mic: TrackModel { data: now, sound: now },
                        sys: TrackModel { data: now, sound: now },
                        sys_heard: false,
                        offset: 0,
                    });
                }
                Err((code, msg)) => {
                    assert_eq!(w.launcher.calls.load(Ordering::SeqCst), calls, "I1: Launcher trotz Ablehnung gestartet");
                    let after = fs::read_dir(w.home.join("data/meetings")).map(|d| d.count()).unwrap_or(0);
                    assert_eq!(before, after, "I1: abgelehnter Start hat Dateien angelegt");
                    if valid {
                        assert!(w.active.is_some() && code == 409, "gültiger Start abgelehnt: {code} {msg}");
                    } else {
                        assert_eq!(code, 400, "I1: ungültiger Start ({body}) gab {code} {msg}");
                    }
                }
            }
        }
        // Zeit vergeht ohne Daten
        12..=19 => {
            let ms = *rng.pick(&[300, 900, 1_500, 2_100, 3_000]);
            trace.push(format!("idle {ms}"));
            w.advance(ms);
            w.session(|s| s.tick());
        }
        // Stopp
        20..=24 => {
            trace.push("stop".into());
            let r = w.call("POST", "/api/meetings/stop", json!({}));
            let Some(a) = w.active.take() else {
                assert_eq!(r.unwrap_err().0, 409);
                return;
            };
            let r = r.unwrap_or_else(|e| panic!("Stopp scheiterte: {e:?}"));
            assert_eq!(r["id"], json!(a.id));
            let saved = w.call("GET", &format!("/api/meetings/{}", a.id), json!({})).unwrap();
            assert_eq!(saved["meeting"]["title"], json!(a.title), "I3: Live-Titel nach dem Stopp verloren");
            w.titles.push((a.id, a.title));
        }
        // Mikrofon oder Call-Ton liefert Daten (Sprache oder digitale Stille)
        25..=74 => {
            let speaker = if rng.below(3) == 0 { Speaker::Gegenüber } else { Speaker::Du };
            let loud = rng.below(4) != 0;
            let ms = *rng.pick(&[100, 400, 900, 1_600, 2_400]);
            trace.push(format!("push {speaker:?} loud={loud} {ms}"));
            w.advance(ms);
            let now = w.now();
            let offset = w.active.as_ref().map_or(0, |a| a.offset);
            let pcm = if loud { speech(ms, offset) } else { vec![0; ms as usize * RATE / 1000] };
            if let Some(a) = &mut w.active {
                a.offset += pcm.len();
                let t = if speaker == Speaker::Du { &mut a.mic } else { &mut a.sys };
                t.data = now;
                if loud {
                    t.sound = now;
                    if speaker == Speaker::Gegenüber {
                        a.sys_heard = true;
                    }
                }
            }
            w.session(|s| {
                s.push(speaker, &pcm).unwrap();
                s.settle();
            });
        }
        // Titel live ändern (auch leer: wird abgelehnt)
        75..=89 => {
            let Some(a) = &w.active else { return };
            let title = rng.pick(&["Angebot Müller", "  Jour fixe  ", "   ", "Kundencall 2", "Ü-Termin"]).to_string();
            trace.push(format!("title {title:?}"));
            let id = a.id.clone();
            let r = w.call("POST", &format!("/api/meetings/{id}/title"), json!({"title": title}));
            if title.trim().is_empty() {
                assert_eq!(r.unwrap_err().0, 400);
            } else {
                assert_eq!(r.unwrap()["meeting"]["title"], json!(title.trim()));
                w.active.as_mut().unwrap().title = title.trim().into();
            }
        }
        // Marker
        _ => {
            let Some(a) = &w.active else { return };
            trace.push("marker".into());
            w.call("POST", &format!("/api/meetings/{}/marker", a.id), json!({"text": "Wichtiger Moment"})).unwrap();
        }
    }
}

fn check(w: &World) {
    // I2: kein Ton von „Nur Text“-Meetings auf der Platte
    for wav in wavs(&w.home) {
        let leaked = w.text_ids.iter().find(|id| wav.to_string_lossy().contains(id.as_str()));
        assert!(leaked.is_none(), "I2: Nur-Text-Meeting hat Audio geschrieben: {}", wav.display());
    }
    let list = w.call("GET", "/api/meetings", json!({})).unwrap();
    // I3: frühere Titel bleiben
    for (id, title) in &w.titles {
        let item = list["items"].as_array().unwrap().iter().find(|m| m["id"] == json!(id)).expect("Meeting fehlt in der Liste");
        assert_eq!(item["title"], json!(title), "I3: Titel nach dem Stopp verändert");
    }
    let Some(a) = &w.active else {
        assert!(list["active"].is_null());
        return;
    };
    let active = &list["active"];
    assert_eq!(active["id"], json!(a.id));
    assert_eq!(active["title"], json!(a.title), "I3: Live-Titel nicht sichtbar");
    assert_eq!(active["mode"], json!(if a.audio { "audio" } else { "text" }));
    // I4: Spurgesundheit und Warnung folgen dem Modell
    let now = w.now();
    let (mic, sys) = (a.mic.health(now), a.sys.health(now));
    assert_eq!(active["tracks"]["mic"]["health"], json!(mic), "I4: Mikrofon-Zustand");
    assert_eq!(active["tracks"]["system"]["health"], json!(sys), "I4: Call-Ton-Zustand");
    let warning = active["warning"].as_str().unwrap_or("");
    let expected = if mic != "ok" {
        "Mikrofon"
    } else if sys == "noData" && a.sys_heard {
        "Call-Ton"
    } else {
        ""
    };
    assert!(
        if expected.is_empty() { warning.is_empty() } else { warning.starts_with(expected) },
        "I4: Warnung {warning:?}, erwartet {expected:?} (Mikrofon {mic}, Call-Ton {sys}, gehört {})",
        a.sys_heard
    );
}

#[test]
fn consent_text_only_title_and_track_warnings_hold_for_random_runs() {
    let (mut started, mut stopped_titles) = (0, 0);
    for seed in 0..SEEDS {
        let mut rng = Rng(seed.wrapping_mul(0xA24B_AED4_963E_E407) ^ 0x7E11);
        let mut w = World::new();
        let mut trace = vec![];
        for _ in 0..STEPS {
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                step(&mut w, &mut rng, &mut trace);
                check(&w);
            }));
            if let Err(e) = result {
                let tail = trace.iter().rev().take(12).rev().cloned().collect::<Vec<_>>().join("\n  ");
                eprintln!("Seed {seed}, Schritt {}:\n  {tail}", trace.len());
                std::panic::resume_unwind(e);
            }
        }
        if w.active.is_some() {
            w.call("POST", "/api/meetings/stop", json!({})).unwrap();
        }
        started += w.meetings;
        stopped_titles += w.titles.len();
    }
    // Das Modell hat die Zustände wirklich besucht
    assert!(started > SEEDS as usize * 2, "zu wenige Starts: {started}");
    assert!(stopped_titles > SEEDS as usize, "zu wenige Stopps: {stopped_titles}");
}

/// Live-Text erscheint in `active` (Absätze, Status „Gesichert bis HH:MM“) und bleibt nach dem Stopp, ohne WAV.
#[test]
fn live_segments_reach_the_active_view_and_survive_stop_without_audio() {
    let mut w = World::new();
    let r = w
        .call("POST", "/api/meetings/start", json!({"privacy": "local", "mode": "text", "title": "Planung", "consent": {"confirmed": true, "by": "chat"}}))
        .unwrap();
    assert_eq!(r["active"]["consent"], json!("chat"));
    for (speaker, loud) in [(Speaker::Du, true), (Speaker::Du, false), (Speaker::Gegenüber, true), (Speaker::Gegenüber, false)] {
        w.advance(3_500);
        let pcm = if loud { speech(3_500, 0) } else { vec![0; 8_000] };
        w.session(|s| {
            s.push(speaker, &pcm).unwrap();
            s.settle();
        });
    }
    let active = w.call("GET", "/api/meetings", json!({})).unwrap()["active"].clone();
    let segs = active["segments"].as_array().unwrap();
    assert!(segs.len() >= 2, "Live-Segmente fehlen: {active}");
    assert!(segs.iter().any(|s| s["speaker"] == "you") && segs.iter().any(|s| s["speaker"] == "them"), "{active}");
    assert!(!active["paragraphs"].as_array().unwrap().is_empty());
    assert!(active["status"].as_str().unwrap().starts_with("Gesichert bis "), "{active}");
    w.active = None;
    let stopped = w.call("POST", "/api/meetings/stop", json!({})).unwrap();
    assert!(stopped["meeting"]["segments"].as_array().unwrap().len() >= 2);
    assert!(wavs(&w.home).is_empty(), "Nur-Text hat Audio geschrieben");
    let notice = w.call("POST", "/api/meetings/notice", json!({"mode": "text", "privacy": "local"})).unwrap();
    assert!(notice["text"].as_str().unwrap().contains("kein Audio"));
}

/// Abgelehnt mit HTTP 400, ohne Launcher-Aufruf: Einwilligung als Zeichenkette, leerer Modus, leerer Speicherort.
#[test]
fn start_rejects_string_consent_and_empty_mode_or_privacy() {
    let w = World::new();
    let ok = json!({"confirmed": true, "by": "verbal"});
    for body in [
        json!({"mode": "text", "privacy": "local", "consent": {"confirmed": "true", "by": "verbal"}}),
        json!({"mode": "", "privacy": "local", "consent": ok}),
        json!({"mode": "text", "privacy": "", "consent": ok}),
        json!({"mode": "", "privacy": "", "consent": ok}),
    ] {
        let (code, msg) = w.call("POST", "/api/meetings/start", body.clone()).unwrap_err();
        assert_eq!(code, 400, "{body}: {code} {msg}");
    }
    assert_eq!(w.launcher.calls.load(Ordering::SeqCst), 0);
}

/// Langsame Erkennung: jeder Aufruf wartet, bis der Test das Tor öffnet (spätestens nach `give_up`).
struct Gate {
    open: Mutex<bool>,
    cv: Condvar,
    calls: AtomicUsize,
    give_up: Duration,
}
impl Gate {
    fn new(give_up: Duration) -> Arc<Self> {
        Arc::new(Self { open: Mutex::new(false), cv: Condvar::new(), calls: AtomicUsize::new(0), give_up })
    }
    fn open(&self) {
        *self.open.lock().unwrap() = true;
        self.cv.notify_all();
    }
}
impl AsrEngine for Gate {
    fn name(&self) -> String {
        "gate".into()
    }
    fn transcribe(&self, _: &[f32], _: u32) -> Result<String, AsrError> {
        let n = self.calls.fetch_add(1, Ordering::SeqCst);
        let open = self.open.lock().unwrap();
        drop(self.cv.wait_timeout_while(open, self.give_up, |open| !*open).unwrap());
        Ok(format!("Satz Nummer {n} zum Angebot"))
    }
}

/// Echte Sitzung mit Testuhr und langsamer Erkennung, ohne `settle()` nach dem Nachschieben.
fn gated_session(dir: &Path, mode: RecordingMode, gate: &Arc<Gate>) -> MeetingSession {
    let consent = RecordingConsent { given_at: 1., by: ConsentChannel::Verbal };
    let mut session = MeetingSession::start(MeetingStore::new(dir), MeetingPrivacy::Local, mode, 1., consent).unwrap();
    session.use_manual_clock(Arc::new(AtomicU64::new(0)));
    let engine: SharedEngine = gate.clone();
    session.set_engine_provider(Arc::new(move || Some(engine.clone())));
    session
}

/// `secs` Sekunden Sprache in 1-s-Paketen, so schnell wie möglich (die Erkennung hängt derweil).
fn flood(session: &mut MeetingSession, secs: usize) {
    for i in 0..secs {
        session.push(Speaker::Du, &speech(1_000, i * RATE)).unwrap();
    }
}

/// Nur Text, Erkennung hängt, 12 min Ton: höchstens eine kleine feste Zahl Fenster wartet (kein Rückstau, der nach
/// jedem Verwurf erneut eingereiht wird). Der zu alte Ton wird verworfen und gemeldet, eingereihte Fenster liefern Text.
#[test]
fn slow_asr_keeps_live_queue_bounded_when_ram_backlog_overflows() {
    let dir = tempfile::tempdir().unwrap();
    let gate = Gate::new(Duration::from_secs(30));
    let mut session = gated_session(dir.path(), RecordingMode::MemoryOnlyTranscript, &gate);
    flood(&mut session, 12 * 60);
    let view = session.live().view();
    assert!(view.warning.as_deref().is_some_and(|w| w.contains("verworfen")), "{:?}", view.warning);
    assert!(view.backlog_sec <= 10. * 60. + 1., "RAM-Rückstand {} s", view.backlog_sec);
    gate.open();
    session.settle();
    let calls = gate.calls.load(Ordering::SeqCst);
    assert!(calls <= 10, "{calls} Fenster dekodiert: die Warteschlange war nicht begrenzt");
    assert!(!session.live().view().segments.is_empty(), "eingereihte Fenster haben keinen Text geliefert");
    drop(session);
}

/// Mit Audio, Erkennung hängt, 11 min Ton: Live schaltet ab und spult zurück. Die schon eingereihten, nun veralteten
/// Fenster dekodiert der Worker nicht mehr (Generation), nur das gerade laufende kommt noch zurück.
#[test]
fn stale_live_jobs_are_skipped_after_rewind() {
    let dir = tempfile::tempdir().unwrap();
    let gate = Gate::new(Duration::from_secs(30));
    let mut session = gated_session(dir.path(), RecordingMode::LocalAudio, &gate);
    flood(&mut session, 11 * 60);
    assert!(!session.live().view().tracks[0].live, "Live hätte nach 10 min Rückstand abschalten müssen");
    gate.open();
    session.settle();
    let calls = gate.calls.load(Ordering::SeqCst);
    assert!(calls <= 2, "{calls} veraltete Fenster trotzdem dekodiert");
    drop(session);
}

/// Abbruch (Fehler, Panik, `Drop` der Aufnahme) wartet nicht auf hängende Erkennungen: unter 500 ms fertig, ohne
/// Resterkennung, mit Hinweis im Meeting. Ebenso endet `settle()` sofort, sobald der Abbruch-Schalter steht.
#[test]
fn cancel_and_abort_return_fast_while_asr_hangs() {
    for mode in [RecordingMode::MemoryOnlyTranscript, RecordingMode::LocalAudio] {
        let dir = tempfile::tempdir().unwrap();
        let gate = Gate::new(Duration::from_secs(3));
        let mut session = gated_session(dir.path(), mode, &gate);
        flood(&mut session, 45);
        session.cancel_handle().store(true, Ordering::Release);
        let t0 = Instant::now();
        session.settle();
        assert!(t0.elapsed() < Duration::from_millis(500), "{mode:?}: settle nach Abbruch dauerte {:?}", t0.elapsed());
        let calls = gate.calls.load(Ordering::SeqCst);
        let t0 = Instant::now();
        let meeting = session.abort(None).unwrap();
        assert!(t0.elapsed() < Duration::from_millis(500), "{mode:?}: Abbruch dauerte {:?}", t0.elapsed());
        assert_eq!(gate.calls.load(Ordering::SeqCst), calls, "{mode:?}: Abbruch hat noch erkannt");
        if mode == RecordingMode::MemoryOnlyTranscript {
            assert!(meeting.capture_warning.as_deref().is_some_and(|w| w.contains("abgebrochen")), "{:?}", meeting.capture_warning);
            assert!(wavs(dir.path()).is_empty(), "Nur-Text hat Audio geschrieben");
        } else {
            assert!(!wavs(dir.path()).is_empty(), "Audio muss nach Abbruch erhalten bleiben");
        }
        gate.open();
    }
}

/// Server für `tests/ui_meetings_parity_e2e.mjs`: echter `Server::start` mit echter Meetings-Erweiterung und
/// echter Sitzung (Wanduhr, Live-Worker). Ein Feeder schiebt alle 100 ms synthetischen Ton nach.
/// Steuerung über stdin: `mute` (Mikrofon liefert nichts; antwortet mit `{"lastMicMs": …}`, der Unixzeit direkt vor dem
/// letzten Paket), `speak` (wieder Ton), `nosys` (Call-Ton digital still),
/// `hum` (Call-Ton hörbar, aber ohne Sprache), `sys` (Call-Ton spricht wieder); stdin zu = Ende.
#[test]
#[ignore = "Browser-Fixture, startet über ui_meetings_parity_e2e.mjs"]
fn browser_fixture() {
    use std::io::BufRead;
    struct Fixture;
    impl Platform for Fixture {
        fn status(&self) -> Value {
            json!({"engineReady": true, "modelLoaded": true, "recording": false, "busy": false})
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path();
    let engine: SharedEngine = Arc::new(Sentences(AtomicUsize::new(0)));
    let launcher = Arc::new(Launcher { calls: AtomicUsize::new(0), slot: Arc::default(), clock: None, engine });
    let ext = MeetingsExtension::new(home, launcher.clone());
    let app = App::new(home, Arc::new(Fixture), Extensions { meetings: Some(Arc::new(ext)), ..Default::default() });
    app.route("POST", "/api/config", &json!({"onboardingDone": true})).unwrap();
    let server = Server::start(app).unwrap();
    // 0 = Mikrofon spricht, 1 = Mikrofon stumm geschaltet (keine Pakete)
    let mic = Arc::new(AtomicU8::new(0));
    // 0 = Call-Ton spricht im Zyklus, 1 = digital still, 2 = leises Brummen (hörbar, die Erkennung findet keine Sprache)
    let sys = Arc::new(AtomicU8::new(0));
    let last_mic_ms = Arc::new(AtomicU64::new(0));
    let feeder = {
        let (slot, mic, sys, last_mic_ms) = (launcher.slot.clone(), mic.clone(), sys.clone(), last_mic_ms.clone());
        std::thread::spawn(move || {
            let mut tick = 0usize;
            loop {
                std::thread::sleep(Duration::from_millis(100));
                tick += 1;
                // 8-s-Zyklus: 0–3 s ich spreche, 4–7 s Gegenüber spricht, dazwischen Stille
                let phase = tick % 80;
                let voice = |from: usize| (from..from + 30).contains(&phase);
                // Ein echtes Mikrofon rauscht leise (etwa -70 dBFS), der Call-Ton ist in Pausen digital still.
                let room = || (0..1600).map(|i| ((i * 7919 + tick * 31) % 41) as i16 - 20).collect::<Vec<_>>();
                let block = |loud: bool, quiet: Vec<i16>| if loud { speech(100, tick * 1600) } else { quiet };
                let done = with(&slot, |s| {
                    if mic.load(Ordering::SeqCst) == 0 {
                        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
                        last_mic_ms.store(now.as_millis() as u64, Ordering::SeqCst);
                        s.push(Speaker::Du, &block(voice(0), room())).unwrap();
                    }
                    let call = match sys.load(Ordering::SeqCst) {
                        1 => vec![0; 1600],
                        2 => (0..1600).map(|i| if i % 2 == 0 { 200 } else { -200 }).collect(),
                        _ => block(voice(40), vec![0; 1600]),
                    };
                    s.push(Speaker::Gegenüber, &call).unwrap();
                });
                if done.is_none() && mic.load(Ordering::SeqCst) == 2 {
                    break;
                }
            }
        })
    };
    println!("{}", json!({"ui": format!("{}{}", server.url, server.ui_path), "home": home.display().to_string()}));
    for line in std::io::stdin().lock().lines() {
        match line.unwrap_or_default().trim() {
            "mute" => {
                mic.store(1, Ordering::SeqCst);
                // Der Feeder schiebt unter dieser Sperre: danach ist das letzte Paket durch und es kommt keins mehr.
                drop(launcher.slot.lock().unwrap_or_else(PoisonError::into_inner));
                println!("{}", json!({"lastMicMs": last_mic_ms.load(Ordering::SeqCst)}));
            }
            "speak" => mic.store(0, Ordering::SeqCst),
            "sys" => sys.store(0, Ordering::SeqCst),
            "nosys" => sys.store(1, Ordering::SeqCst),
            "hum" => sys.store(2, Ordering::SeqCst),
            _ => {}
        }
    }
    mic.store(2, Ordering::SeqCst);
    launcher.slot.lock().unwrap_or_else(PoisonError::into_inner).take();
    feeder.join().unwrap();
}
