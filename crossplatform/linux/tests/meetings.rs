//! Meetings unter Linux über den echten Weg: `MeetingsExtension` → `LinuxMeetingLauncher` → echte Aufnahmeprogramme als
//! Kindprozesse → `MeetingSession`. Ersetzt sind nur `pactl` (Antworten aus dem Speicher), der Inhalt der Aufnahmeprogramme
//! (ein Skript liest aus einer FIFO) und das Sprachmodell. Die Attrappe verhält sich wie PipeWire 1.4: Ein Ziel, das sie nicht
//! kennt, nimmt sie nicht als Fehler, sondern nimmt das Mikrofon auf.
//!
//! Modell (Zufallsläufe mit Testuhr). Invarianten:
//!   I1  Ohne gültiges Einverständnis startet nichts: kein Meeting, kein Aufnahmeprogramm.
//!   I2  „Nur Text“ schreibt nie Ton auf die Platte, weder während noch nach der Aufnahme.
//!   I3  Aufnahmeprogramme laufen nur während eines Meetings, genau eins je vorhandener Spur, danach ist jedes abgeholt.
//!   I4  „Ich“ enthält nur das Mikrofon, „Gegenüber“ nur den Call-Ton, vollständig.
//!   I5  Über 2 s ohne Ton oder Daten warnt das Mikrofon, vorher nie; ein fehlender Call-Ton wird genannt und verdeckt es nie.
//!   I6  Der Speicherort steht ab dem Start fest. Lokale Meetings sehen weder Agents noch Webhooks.
//!   I7  In der Pause läuft kein Aufnahmeprogramm und keine Uhr, es warnt keine Spur, und kein Text liegt in ihr.
//!   I8  Fortsetzen verlässt die Pause nur mit mindestens einer offenen Spur, sonst nennt es den Grund.
//!   I9  Wer in der Pause stoppt, beendet das Meeting zur Uhrzeit des Stopps. Die Dauer zählt die Pause nicht.

mod support;

use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    fs::{self, File},
    io::Write,
    os::{fd::{AsRawFd, BorrowedFd, OwnedFd}, unix::fs::PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst},
        Arc, Mutex,
    },
    thread::{self, ThreadId},
    time::{Duration, Instant},
};
use support::{eventually, http, Rng};
use tell_core::{
    asr::{AsrEngine, AsrError, SharedEngine},
    platform::{mic::CaptureCommand, CmdOutput, ScriptedRunner},
};
use tell_desktop::{
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    meetings::{Meeting, MeetingSession, MeetingStore},
    server::{App, Extension, Extensions, Platform, Port, Server},
};
use tell_linux::{
    linux_capture::{Audio, CaptureStatus},
    meetings::{LinuxMeetingLauncher, Recognition},
};

const RATE: u64 = 16_000;
const MIC: usize = 0;
const CALL: usize = 1;
/// Lautstärke je Quelle: So verrät jede Probe, woher sie kommt
const LOUD: [i16; 2] = [6_000, 12_000];

fn sound(source: usize, ms: u64) -> Vec<i16> {
    (0..ms * RATE / 1000).map(|i| (LOUD[source] + (i % 50) as i16) * if i / 8 % 2 == 0 { 1 } else { -1 }).collect()
}

fn origin(sample: i16) -> Option<usize> {
    (0..2).find(|s| (LOUD[*s]..LOUD[*s] + 50).contains(&sample.abs()))
}

// MARK: Rechner mit Ton

/// Ein Zombie ist beendet. Enkel holt PID 1 ab, in der Codex-Cloud nie und in der Claude-Cloud spät: Am 24.12.2026 zählten
/// sie hier noch als laufend.
fn alive(pid: &u32) -> bool {
    match fs::read_to_string(format!("/proc/{pid}/stat")) {
        Ok(s) => !s.rsplit_once(") ").unwrap().1.starts_with(['Z', 'X']),
        // ESRCH: zwischen Öffnen und Lesen verschwunden
        Err(e) => e.kind() != std::io::ErrorKind::NotFound && e.raw_os_error() != Some(3),
    }
}

struct Desk {
    default_source: String,
    /// (Name, Bluetooth)
    sources: Vec<(&'static str, bool)>,
    sink: String,
    monitors: Vec<&'static str>,
}

/// Tonanlage: Geräte, Aufnahmeprogramme und ihre Prozessnummern. Liegt außerhalb des Datenordners von Tell.
struct Studio {
    dir: tempfile::TempDir,
    desk: Arc<Mutex<Desk>>,
    /// Immer offen, damit ein Aufnahmeprogramm nie am Dateiende ankommt
    pipes: [File; 2],
    commands: Arc<Mutex<Vec<CaptureCommand>>>,
    /// Threads, die je ein Aufnahmeprogramm gestartet haben: Jedes Meeting hat genau einen eigenen
    recorders: Arc<Mutex<HashSet<ThreadId>>>,
    /// Je Quelle: Das Aufnahmeprogramm startet, kommt aber nicht ans Gerät und endet sofort mit Fehler
    refused: Arc<[AtomicBool; 2]>,
}

impl Studio {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let pipes = ["mic", "call"].map(|name| {
            let path = dir.path().join(name);
            assert!(Command::new("mkfifo").arg(&path).status().unwrap().success());
            File::options().read(true).write(true).open(path).unwrap()
        });
        let desk = Desk { default_source: "mikrofon".into(), sources: vec![("mikrofon", false)], sink: "boxen".into(), monitors: vec!["boxen"] };
        Self { dir, desk: Arc::new(Mutex::new(desk)), pipes, commands: Arc::default(), recorders: Arc::default(), refused: Arc::default() }
    }

    fn set_output(&self, sink: &str, monitors: &[&'static str]) {
        let mut desk = self.desk.lock().unwrap();
        (desk.sink, desk.monitors) = (sink.into(), monitors.to_vec());
    }

    fn refuse(&self, sources: [bool; 2]) {
        self.refused.iter().zip(sources).for_each(|(r, refused)| r.store(refused, SeqCst));
    }

    fn audio(&self, tools: &[&str]) -> Audio {
        let desk = self.desk.clone();
        let runner = ScriptedRunner::new(tools, move |c| {
            let d = desk.lock().unwrap();
            let args: Vec<&str> = c.args.iter().map(String::as_str).collect();
            Ok(CmdOutput::ok(&match args[..] {
                ["--help"] => "  -a, --raw   RAW mode".into(),
                ["get-default-source"] => d.default_source.clone(),
                ["get-default-sink"] => d.sink.clone(),
                ["list", "short", "sources"] => {
                    let monitors = d.monitors.iter().map(|m| format!("{m}.monitor"));
                    d.sources.iter().map(|s| s.0.to_string()).chain(monitors).enumerate().map(|(i, n)| format!("{i}\t{n}\tPipeWire\n")).collect()
                }
                ["list", "sources"] => {
                    let mics = d.sources.iter().map(|(n, bt)| format!("Source #1\n\tName: {n}\n\tMonitor of Sink: n/a\n\tapi: {}\n", if *bt { "bluez5" } else { "alsa" }));
                    let monitors = d.monitors.iter().map(|m| format!("Source #2\n\tName: {m}.monitor\n\tMonitor of Sink: {m}\n"));
                    mics.chain(monitors).collect()
                }
                _ => return Ok(CmdOutput::fail(1, "unbekannt")),
            }))
        });
        let (dir, desk, commands, recorders) = (self.dir.path().to_path_buf(), self.desk.clone(), self.commands.clone(), self.recorders.clone());
        let refused = self.refused.clone();
        let launch = move |c: &CaptureCommand| {
            commands.lock().unwrap().push(c.clone());
            recorders.lock().unwrap().insert(thread::current().id());
            let source = Self::connected(&desk.lock().unwrap(), c);
            // Startskript mit eigenem Kind, wie ein Wrapper um `pw-record`: Wer nur das Skript beendet, lässt das Mikrofon offen
            let mut sh = Command::new("sh");
            if refused[source].load(SeqCst) {
                sh.args(["-c", "exit 1"]);
                return sh;
            }
            sh.args(["-c", r#"cat "$1" & echo "$0 $PPID $$ $!" >> "$2"; wait"#, ["mic", "call"][source]]);
            sh.arg(dir.join(["mic", "call"][source])).arg(dir.join("pids"));
            sh
        };
        Audio { runner: Arc::new(runner), launch: Arc::new(launch) }
    }

    /// Womit PipeWire die Aufnahme verbindet
    fn connected(d: &Desk, c: &CaptureCommand) -> usize {
        let args = c.args.join(" ");
        let named = |prefix: &str| c.args.iter().find_map(|a| a.strip_prefix(prefix)).map(str::to_string);
        let call = match c.program {
            "pw-record" => args.contains("stream.capture.sink=true") && named("--target=").is_none_or(|t| d.monitors.contains(&t.as_str())),
            _ => named("--device=").is_some_and(|t| t.strip_suffix(".monitor").is_some_and(|m| d.monitors.contains(&m))),
        };
        if call { CALL } else { MIC }
    }

    /// Jede gestartete Spur: `(Quelle, Wächter-PID [direktes Kind von Tell], Wrapper-PID, Enkel-PID)`
    fn groups(&self) -> Vec<(usize, u32, u32, u32)> {
        let list = fs::read_to_string(self.dir.path().join("pids")).unwrap_or_default();
        list.lines()
            .map(|l| {
                let mut words = l.split(' ');
                let source = usize::from(words.next() == Some("call"));
                let next = |w: &mut std::str::Split<'_, char>| w.next().unwrap().parse().unwrap();
                (source, next(&mut words), next(&mut words), next(&mut words))
            })
            .collect()
    }
    /// Alle je gestarteten Wrapper und Enkel: (Quelle, Nummer)
    fn started(&self) -> Vec<(usize, u32)> {
        self.groups().into_iter().flat_map(|(s, _, w, c)| [(s, w), (s, c)]).collect()
    }
    fn running(&self, source: usize) -> Vec<u32> {
        self.started().into_iter().filter(|(s, pid)| *s == source && alive(pid)).map(|(_, pid)| pid).collect()
    }
    /// Direkte Kinder (Wächter) muss Tell sofort abgeholt haben (kein Zombie); Enkel holt PID 1 asynchron ab, keiner darf leben.
    fn assert_all_ended(&self, when: &str) {
        for (source, guard, wrapper, cat) in self.groups() {
            assert!(!Path::new(&format!("/proc/{guard}")).exists(), "I3: {when}: Zombie {guard}");
            for pid in [wrapper, cat] {
                let until = Instant::now() + Duration::from_secs(2);
                while alive(&pid) && Instant::now() < until {
                    thread::sleep(Duration::from_millis(5));
                }
                assert!(!alive(&pid), "I3: {when}: Aufnahmeprogramm {pid} ({source}) läuft weiter");
            }
        }
    }
    fn play(&self, source: usize, pcm: &[i16]) {
        let bytes: Vec<u8> = pcm.iter().flat_map(|s| s.to_le_bytes()).collect();
        (&self.pipes[source]).write_all(&bytes).unwrap();
    }
    fn unplug(&self, source: usize) {
        for pid in self.running(source) {
            let _ = Command::new("kill").args(["-9", &pid.to_string()]).stderr(Stdio::null()).status();
        }
    }
}

// MARK: Spracherkennung und Launcher

/// Nennt, aus welcher Quelle der Ton stammt, und nummeriert, damit kein Satz als Echo gilt
struct Listener(AtomicUsize);
impl AsrEngine for Listener {
    fn name(&self) -> String {
        "test".into()
    }
    fn transcribe(&self, pcm: &[f32], _: u32) -> Result<String, AsrError> {
        let n = self.0.fetch_add(1, SeqCst);
        let lines = ["Wir gehen das Angebot durch", "Der Termin passt mir gut", "Ich schicke die Unterlagen heute", "Dann machen wir es so"];
        Ok(match pcm.iter().find_map(|x| origin((x * 32768.) as i16)) {
            Some(source) => format!("{} {}, Nummer {n}", ["Mikrofon:", "Anruf:"][source], lines[n % lines.len()]),
            None => String::new(),
        })
    }
}

struct Model {
    missing: Option<String>,
    slow: Duration,
}
impl Recognition for Model {
    fn missing(&self) -> Option<String> {
        self.missing.clone()
    }
    fn load(&self) -> Result<SharedEngine, String> {
        std::thread::sleep(self.slow);
        self.missing.clone().map_or_else(|| Ok(Arc::new(Listener(AtomicUsize::new(0))) as SharedEngine), Err)
    }
}

/// Der echte Launcher; der Test bekommt dazu die Zähler der Aufnahme und stellt auf Wunsch die Uhr
struct Watched {
    inner: LinuxMeetingLauncher,
    clock: Option<Arc<AtomicU64>>,
    status: Mutex<Option<Arc<Mutex<CaptureStatus>>>>,
}
impl MeetingLauncher for Watched {
    fn start(&self, mut session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        if let Some(clock) = &self.clock {
            session.use_manual_clock(clock.clone());
        }
        let active = self.inner.launch(session)?;
        *self.status.lock().unwrap() = Some(active.capture.status_handle());
        Ok(Box::new(active))
    }
}

const TOOLS: &[&str] = &["pactl", "pw-record"];

struct World {
    studio: Studio,
    home: tempfile::TempDir,
    clock: Option<Arc<AtomicU64>>,
    launcher: Arc<Watched>,
    ext: Option<MeetingsExtension>,
}

impl World {
    fn with(clock: bool, tools: &[&str], model: Model) -> Self {
        let (studio, home) = (Studio::new(), tempfile::tempdir().unwrap());
        let clock = clock.then(|| Arc::new(AtomicU64::new(1_000_000)));
        let inner = LinuxMeetingLauncher::new(studio.audio(tools), Arc::new(model));
        let launcher = Arc::new(Watched { inner, clock: clock.clone(), status: Mutex::default() });
        let ext = Some(MeetingsExtension::new(home.path(), launcher.clone()));
        Self { studio, home, clock, launcher, ext }
    }
    fn new() -> Self {
        Self::with(false, TOOLS, Model { missing: None, slow: Duration::ZERO })
    }
    fn call(&self, method: &str, path: &str, body: Value) -> Result<Value, (u16, String)> {
        self.ext.as_ref().unwrap().handle(method, path, &body).map_err(|e| (e.0, e.1))
    }
    fn start(&self, mode: &str, privacy: &str) -> String {
        let body = json!({"mode": mode, "privacy": privacy, "title": "Jour fixe", "consent": {"confirmed": true, "by": "verbal"}});
        self.call("POST", "/api/meetings/start", body).unwrap()["active"]["id"].as_str().unwrap().into()
    }
    fn stop(&self) -> Value {
        self.call("POST", "/api/meetings/stop", json!({})).unwrap()
    }
    fn active(&self) -> Value {
        self.call("GET", "/api/meetings", json!({})).unwrap()["active"].clone()
    }
    fn warning(&self) -> String {
        self.active()["warning"].as_str().unwrap_or("").into()
    }
    fn status(&self) -> CaptureStatus {
        self.launcher.status.lock().unwrap().as_ref().unwrap().lock().unwrap().clone()
    }
    /// Ton abspielen und warten, bis die Aufnahme ihn hat
    fn play(&self, source: usize, pcm: &[i16]) {
        let want = self.status().received[source] + pcm.len() as u64;
        self.studio.play(source, pcm);
        eventually("Ton kommt an", || self.status().received[source] >= want);
    }
    fn config(&self, config: Value) {
        fs::write(self.home.path().join("config.json"), config.to_string()).unwrap();
    }
    /// Was ein Start hinterlässt: Dateien und die Zahl der Meetings, die je ein Aufnahmeprogramm gestartet haben. Das laufende
    /// Meeting (`active`) arbeitet nebenher weiter: Seine Zwischendatei (`write_atomic`) kommt und geht jederzeit und zählt nicht,
    /// und ein getrenntes Gerät öffnet es nach 2 s in seinem eigenen Thread neu.
    fn traces(&self, active: Option<&str>) -> (BTreeSet<String>, usize) {
        let own = active.map(|id| format!(".{id}.json-"));
        let entries = fs::read_dir(self.home.path().join("data/meetings")).into_iter().flatten();
        let names = entries.map(|e| e.unwrap().file_name().into_string().unwrap());
        let saving = |name: &String| own.as_ref().is_some_and(|own| name.starts_with(own) && name.ends_with(".tmp"));
        (names.filter(|n| !saving(n)).collect(), self.studio.recorders.lock().unwrap().len())
    }
}

fn files(root: &Path) -> Vec<PathBuf> {
    let entries = fs::read_dir(root).into_iter().flatten().flatten().map(|e| e.path());
    entries.flat_map(|p| if p.is_dir() { files(&p) } else { vec![p] }).collect()
}

/// Dateien, in denen Ton steckt: am Namen oder am Inhalt (jede Folge von acht Proben einer Quelle, in jeder Ausrichtung)
fn audio_files(root: &Path) -> Vec<PathBuf> {
    let has_sound = |bytes: &[u8]| {
        (0..2.min(bytes.len())).any(|shift| {
            let samples: Vec<_> = bytes[shift..].as_chunks().0.iter().map(|b| origin(i16::from_le_bytes(*b))).collect();
            samples.windows(8).any(|w| w[0].is_some() && w.iter().all(|s| *s == w[0]))
        })
    };
    files(root).into_iter().filter(|p| p.to_string_lossy().contains(".wav") || fs::read(p).is_ok_and(|b| has_sound(&b))).collect()
}

/// Proben einer gespeicherten Spur, ohne Dateikopf
fn track(home: &Path, id: &str, name: &str) -> Vec<i16> {
    let wavs: Vec<_> = files(home).into_iter().filter(|p| p.to_string_lossy().contains(id) && p.parent().unwrap().ends_with(name) && p.extension().is_some_and(|e| e == "wav")).collect();
    assert_eq!(wavs.len(), 1, "eine Aufnahme je Spur: {wavs:?}");
    fs::read(&wavs[0]).unwrap()[44..].as_chunks().0.iter().map(|b| i16::from_le_bytes(*b)).collect()
}

fn assert_track(home: &Path, id: &str, source: usize, loud: usize) {
    let pcm = track(home, id, ["mic", "system"][source]);
    let foreign = pcm.iter().filter(|s| origin(**s).is_some_and(|o| o != source)).count();
    assert_eq!(foreign, 0, "I4: fremder Ton in Spur {source}");
    assert_eq!(pcm.iter().filter(|s| origin(**s) == Some(source)).count(), loud, "I4: Spur {source} unvollständig");
}

// MARK: Modell

#[derive(Clone, Copy)]
struct Lane {
    data: u64,
    sound: u64,
    /// Aufnahmeprogramm läuft
    open: bool,
    /// laut aufgenommene Proben
    loud: usize,
    /// Stille am Stück seit dem letzten Ton
    quiet_ms: u64,
}
impl Lane {
    fn health(self, now: u64) -> &'static str {
        match (now - self.data > 2_000, now - self.sound > 2_000) {
            (true, _) => "noData",
            (_, true) => "silent",
            _ => "ok",
        }
    }
}

struct Active {
    id: String,
    audio: bool,
    sink: bool,
    lanes: [Lane; 2],
    call_heard: bool,
    /// Pausiert: Stand der Uhr im Meeting, der bis zum Fortsetzen stehen bleibt
    paused: Option<f64>,
    paused_ms: u64,
}

/// I7: Nichts Gesagtes liegt in einer Pause, und jede Pause steht als Paar im Meeting (nur die letzte darf offen sein).
fn assert_pauses(home: &Path, id: &str) -> Meeting {
    let m = MeetingStore::new(home).get_optional(id).unwrap().unwrap();
    let marks: Vec<_> = m.markers.iter().filter(|k| k.kind.is_some()).collect();
    for (i, k) in marks.iter().enumerate() {
        assert_eq!(k.text, ["Pausiert", "Fortgesetzt"][i % 2], "I7: {marks:?}");
    }
    for pair in marks.chunks(2) {
        let (from, to) = (pair[0].ts_sec, pair.get(1).map_or(f64::MAX, |k| k.ts_sec));
        for s in &m.segments {
            assert!(s.end_sec.unwrap() <= from + 1e-3 || s.ts_sec >= to - 1e-3, "I7: {s:?} in der Pause {from}–{to}");
        }
    }
    m
}

fn start_request(rng: &mut Rng) -> (Value, bool) {
    let good = ["verbal", "chat", "invitation"].map(|by| json!({"confirmed": true, "by": by}));
    let bad = [
        None,
        Some(json!(true)),
        Some(json!({"confirmed": false, "by": "verbal"})),
        Some(json!({"confirmed": "true", "by": "chat"})),
        Some(json!({"confirmed": true})),
        Some(json!({"confirmed": true, "by": "telepathie"})),
        Some(json!({"by": "invitation"})),
    ];
    let valid = rng.below(3) > 0;
    let (mode, privacy) = (["text", "audio"][rng.below(2)], ["local", "standard"][rng.below(2)]);
    let mut body = json!({"mode": mode, "privacy": privacy});
    if let Some(c) = if valid { Some(good[rng.below(3)].clone()) } else { bad[rng.below(bad.len())].clone() } {
        body["consent"] = c;
    }
    (body, valid)
}

struct Run {
    w: World,
    active: Option<Active>,
    text_only: Vec<String>,
    /// Speicherort je Meeting, wie beim Start gewählt
    privacy: BTreeMap<String, String>,
    trace: Vec<String>,
    visits: BTreeMap<&'static str, usize>,
}

impl Run {
    fn now(&self) -> u64 {
        self.w.clock.as_ref().unwrap().load(SeqCst)
    }
    fn advance(&self, ms: u64) {
        self.w.clock.as_ref().unwrap().fetch_add(ms, SeqCst);
    }
    fn visit(&mut self, what: &'static str) {
        *self.visits.entry(what).or_default() += 1;
    }

    fn step(&mut self, rng: &mut Rng) {
        match rng.below(if self.active.is_some() { 100 } else { 12 }) {
            0..=11 => self.start(rng),
            12..=59 => {
                let (source, loud, ms) = (rng.below(2), rng.below(4) > 0, [100, 400, 900, 1_600, 2_400][rng.below(5)]);
                self.trace.push(format!("Ton {source} laut={loud} {ms} ms"));
                self.advance(ms);
                let now = self.now();
                let a = self.active.as_mut().unwrap();
                if !a.lanes[source].open || a.paused.is_some() {
                    return;
                }
                a.lanes[source].data = now;
                if loud {
                    a.lanes[source].sound = now;
                    a.lanes[source].loud += (ms * RATE / 1000) as usize;
                    a.lanes[source].quiet_ms = 0;
                    a.call_heard |= source == CALL;
                } else {
                    a.lanes[source].quiet_ms += ms;
                }
                let pcm = if loud { sound(source, ms) } else { vec![0; (ms * RATE / 1000) as usize] };
                self.w.play(source, &pcm);
            }
            60..=67 => self.pause_or_resume(rng),
            68..=79 => {
                let ms = [300, 900, 1_500, 2_100, 3_000][rng.below(5)];
                self.trace.push(format!("Pause {ms} ms"));
                self.advance(ms);
            }
            80..=84 => {
                let source = rng.below(2);
                self.trace.push(format!("Gerät {source} weg"));
                self.visit("Gerät weg");
                self.w.studio.unplug(source);
                let a = self.active.as_mut().unwrap();
                a.lanes[source].open &= a.paused.is_some(); // in der Pause ist ohnehin keins offen
            }
            85..=91 => {
                let id = self.active.as_ref().unwrap().id.clone();
                self.trace.push("Speicherort ändern, Marker, Notiz".into());
                for privacy in ["standard", "local"] {
                    let r = self.w.call("POST", &format!("/api/meetings/{id}/privacy"), json!({"privacy": privacy}));
                    assert_eq!(r.unwrap_err().0, 409, "I6: Speicherort im laufenden Meeting änderbar");
                }
                self.w.call("POST", &format!("/api/meetings/{id}/marker"), json!({"text": "Wichtiger Moment"})).unwrap();
                self.w.call("PUT", &format!("/api/meetings/{id}/notes"), json!({"noteId": "n1", "text": "Angebot bis Freitag", "anchorSec": 1})).unwrap();
            }
            _ => self.stop(),
        }
    }

    /// Pausieren schließt beide Programme, Fortsetzen öffnet sie im selben Meeting. Doppelt ändert nichts.
    fn pause_or_resume(&mut self, rng: &mut Rng) {
        let pause = self.active.as_ref().unwrap().paused.is_none() == (rng.below(4) > 0);
        if !pause && self.active.as_ref().unwrap().paused.is_some() && rng.below(3) == 0 {
            return self.resume_without_devices();
        }
        let path = if pause { "/api/meetings/pause" } else { "/api/meetings/resume" };
        self.trace.push(path.into());
        let r = self.w.call("POST", path, json!({})).unwrap()["active"].clone();
        assert_eq!(r["paused"], pause, "{r}");
        let now = self.now();
        let a = self.active.as_mut().unwrap();
        assert_eq!(r["id"], json!(a.id), "I7: neues Meeting statt desselben");
        match (pause, a.paused) {
            (true, None) => {
                (a.paused, a.paused_ms) = (r["elapsedSec"].as_f64(), now);
                self.w.studio.assert_all_ended("in der Pause");
                self.visit("pausiert");
            }
            (false, Some(_)) => {
                a.paused = None;
                for (lane, open) in a.lanes.iter_mut().zip([true, a.sink]) {
                    *lane = Lane { data: now, sound: now, open, loud: lane.loud, quiet_ms: 0 };
                }
                a.call_heard = false;
                let sink = a.sink;
                eventually("Aufnahmeprogramme laufen wieder", || self.w.studio.running(MIC).len() == 2 && self.w.studio.running(CALL).len() == if sink { 2 } else { 0 });
                self.visit("fortgesetzt");
            }
            _ => self.visit("doppelt"),
        }
    }

    /// Erst sind keine Geräte da, dann lässt sich keins öffnen: `check` prüft danach, dass die Pause unverändert gilt
    fn resume_without_devices(&mut self) {
        let resume = |run: &mut Self, what: &'static str, reason: &str| {
            run.trace.push(what.into());
            let (code, message) = run.w.call("POST", "/api/meetings/resume", json!({})).unwrap_err();
            assert!(code == 500 && message.contains("bleibt pausiert") && message.contains(reason), "I8: {code} {message}");
            run.visit(what);
        };
        let gone = Desk { default_source: String::new(), sources: vec![], sink: String::new(), monitors: vec![] };
        let desk = std::mem::replace(&mut *self.w.studio.desk.lock().unwrap(), gone);
        resume(self, "ohne Gerät fortgesetzt", "Mikrofon fehlt");
        *self.w.studio.desk.lock().unwrap() = desk;
        self.w.studio.refuse([true; 2]);
        resume(self, "Gerät verweigert", "Mikrofon geht nicht auf");
        self.w.studio.refuse([false; 2]);
    }

    fn start(&mut self, rng: &mut Rng) {
        let (body, valid) = start_request(rng);
        if self.active.is_none() {
            match rng.below(4) {
                0 => self.w.studio.set_output("auto_null", &["auto_null"]),
                1 => self.w.studio.set_output("", &[]),
                _ => self.w.studio.set_output("boxen", &["boxen"]),
            }
        }
        let sink = self.w.studio.desk.lock().unwrap().sink == "boxen";
        self.trace.push(format!("Start {body} gültig={valid} Ausgabegerät={sink}"));
        let active = self.active.as_ref().map(|a| a.id.clone());
        let before = self.w.traces(active.as_deref());
        let r = self.w.call("POST", "/api/meetings/start", body.clone());
        if valid && self.active.is_none() {
            let r = r.unwrap_or_else(|e| panic!("gültiger Start abgelehnt: {e:?}"));
            let id = r["active"]["id"].as_str().unwrap().to_string();
            let audio = body["mode"] == "audio";
            if !audio {
                self.text_only.push(id.clone());
            }
            self.privacy.insert(id.clone(), body["privacy"].as_str().unwrap().into());
            let now = self.now();
            let lane = |open| Lane { data: now, sound: now, open, loud: 0, quiet_ms: 0 };
            self.active = Some(Active { id, audio, sink, lanes: [lane(true), lane(sink)], call_heard: false, paused: None, paused_ms: 0 });
            self.visit(if sink { "beide Spuren" } else { "nur Mikrofon" });
            // Das Skript meldet seine Nummern kurz nach dem Start
            eventually("Aufnahmeprogramme laufen", || self.w.studio.running(MIC).len() == 2 && self.w.studio.running(CALL).len() == if sink { 2 } else { 0 });
        } else {
            let (code, message) = r.expect_err("I1: Start ohne gültiges Einverständnis oder doppelt");
            assert_eq!(code, if valid { 409 } else { 400 }, "I1: {message}");
            let after = self.w.traces(active.as_deref());
            assert_eq!(before, after, "I1: abgelehnter Start hat Spuren hinterlassen");
            self.visit("abgelehnt");
        }
    }

    fn stop(&mut self) {
        self.trace.push("Stopp".into());
        let a = self.active.take().unwrap();
        let warning = self.w.stop()["warning"].as_str().unwrap_or("").to_string();
        if let Some(at) = a.paused {
            self.visit("in der Pause beendet");
            assert_eq!(a.lanes[MIC].open, !warning.starts_with("Mikrofon"), "I5: Stopp in der Pause meldet {warning:?}");
            let m = assert_pauses(self.w.home.path(), &a.id);
            assert!((m.duration_sec - at).abs() < 1e-3, "I7: Dauer {} statt {at}", m.duration_sec);
            let pause = m.markers.iter().rfind(|k| k.kind.is_some()).unwrap().ts_sec;
            let end = pause + (self.now() - a.paused_ms) as f64 / 1000.;
            assert!((m.end_sec() - end).abs() < 1e-3, "I9: Ende {} statt {end}", m.end_sec());
        }
        self.w.studio.assert_all_ended("nach dem Stopp");
        let saved = self.w.call("GET", &format!("/api/meetings/{}", a.id), json!({})).unwrap()["meeting"].clone();
        if a.audio {
            for source in [MIC, CALL] {
                assert_track(self.w.home.path(), &a.id, source, a.lanes[source].loud);
            }
            self.visit("mit Audio beendet");
        } else {
            self.visit("Nur Text beendet");
        }
        assert_pauses(self.w.home.path(), &a.id);
        for segment in saved["segments"].as_array().unwrap() {
            let (who, text) = (segment["speaker"].as_str().unwrap(), segment["text"].as_str().unwrap());
            assert_eq!(who == "them", text.starts_with("Anruf:"), "I4: falscher Sprecher: {segment}");
        }
        let r = self.w.call("POST", &format!("/api/meetings/{}/privacy", a.id), json!({"privacy": "standard"}));
        assert_eq!(r.unwrap_err().0, 403, "I6: Speicherort nach dem Meeting änderbar");
    }

    fn check(&mut self) {
        let home = self.w.home.path();
        let leaked: Vec<_> = audio_files(home).into_iter().filter(|p| !self.privacy.keys().any(|id| !self.text_only.contains(id) && p.to_string_lossy().contains(id.as_str()))).collect();
        assert!(leaked.is_empty(), "I2: „Nur Text“ hat Ton geschrieben: {leaked:?}");
        let list = self.w.call("GET", "/api/meetings", json!({})).unwrap();
        for item in list["items"].as_array().unwrap() {
            assert_eq!(item["privacy"], json!(self.privacy[item["id"].as_str().unwrap()]), "I6: Speicherort verändert");
        }
        let exportable = MeetingStore::new(home).exportable().unwrap();
        assert!(exportable.iter().all(|m| self.privacy[&m.id] == "standard"), "I6: lokales Meeting für Sync und Agents sichtbar");
        let Some(a) = &self.active else {
            assert!(list["active"].is_null());
            return;
        };
        if let Some(at) = a.paused {
            // I7: In der Pause läuft kein Aufnahmeprogramm, steht die Uhr und warnt keine Spur
            self.w.studio.assert_all_ended("in der Pause");
            let v = self.w.active();
            assert_eq!((&v["paused"], &v["elapsedSec"], &v["status"]), (&json!(true), &json!(at), &json!("Pausiert")), "I7: {v}");
            assert!(v["warning"].is_null() && v["micLevel"] == 0. && v["sysLevel"] == 0., "I7: {v}");
            assert_pauses(home, &a.id);
            return;
        }
        let now = self.now();
        let health = a.lanes.map(|l| l.health(now));
        let mut expected = vec![];
        if !a.lanes[MIC].open {
            expected.push("Mikrofon wurde getrennt");
        }
        match health[MIC] {
            "noData" => expected.push("Mikrofon liefert seit"),
            "silent" => expected.push("Mikrofon ist seit"),
            _ if a.lanes[MIC].open && a.lanes[MIC].quiet_ms >= 1_200 => expected.push("Mikrofon ist stumm."),
            _ => {}
        }
        if !a.sink {
            expected.push("Kein Call-Ton: Es gibt gerade kein Ausgabegerät");
        } else if !a.lanes[CALL].open {
            expected.push("Call-Ton wurde getrennt");
        }
        let mic_alarm = health[MIC] != "ok" || !a.lanes[MIC].open;
        let ok = || {
            let v = self.w.active();
            let warning = v["warning"].as_str().unwrap_or("");
            v["tracks"]["mic"]["health"] == health[MIC]
                && v["tracks"]["system"]["health"] == health[CALL]
                && expected.iter().all(|e| warning.contains(e))
                && (!expected.is_empty() || warning.is_empty() || (health[CALL] == "noData" && a.call_heard && warning.starts_with("Call-Ton kommt")))
                && (!mic_alarm || warning.starts_with("Mikrofon"))
        };
        // Die Anzeige folgt der Testuhr mit dem nächsten Takt (20 ms)
        let deadline = Instant::now() + Duration::from_secs(5);
        while !ok() {
            assert!(Instant::now() < deadline, "I5: erwartet {health:?} und {expected:?}, bekommen {}", self.w.active());
            std::thread::sleep(Duration::from_millis(3));
        }
        if mic_alarm {
            self.visit("Mikrofon warnt");
        }
    }
}

#[test]
fn mbt_consent_text_only_two_tracks_warnings_and_privacy_hold_for_random_runs() {
    let next = AtomicUsize::new(0);
    let visits: Mutex<BTreeMap<&'static str, usize>> = Mutex::default();
    std::thread::scope(|s| {
        for _ in 0..8 {
            s.spawn(|| loop {
                let seed = next.fetch_add(1, SeqCst);
                if seed >= 48 {
                    return;
                }
                let mut rng = Rng::new(seed as u64 + 20261222);
                let w = World::with(true, TOOLS, Model { missing: None, slow: Duration::ZERO });
                let mut run = Run { w, active: None, text_only: vec![], privacy: BTreeMap::new(), trace: vec![], visits: BTreeMap::new() };
                for _ in 0..45 {
                    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        run.step(&mut rng);
                        run.check();
                    }));
                    if let Err(e) = result {
                        eprintln!("Lauf {seed}, Schritt {}:\n  {}", run.trace.len(), run.trace.iter().rev().take(8).rev().cloned().collect::<Vec<_>>().join("\n  "));
                        std::panic::resume_unwind(e);
                    }
                }
                // Tell endet mitten im Meeting
                run.w.ext = None;
                run.w.studio.assert_all_ended("nach dem Ende von Tell");
                let mut all = visits.lock().unwrap();
                for (k, n) in run.visits {
                    *all.entry(k).or_default() += n;
                }
            });
        }
    });
    let visits = visits.into_inner().unwrap();
    for state in ["beide Spuren", "nur Mikrofon", "abgelehnt", "Gerät weg", "mit Audio beendet", "Nur Text beendet", "Mikrofon warnt", "pausiert", "fortgesetzt", "doppelt", "ohne Gerät fortgesetzt", "Gerät verweigert", "in der Pause beendet"] {
        assert!(visits.get(state).is_some_and(|n| *n >= 10), "zu selten besucht: {state} in {visits:?}");
    }
}

// MARK: Einzelne Wege mit echter Uhr

/// Ein Prozess, der während des Meetings startet, erbt `meeting.lock` bis zu seinem `exec`. Die Kopie teilt sich die Sperre mit
/// dem Original, genau wie dieses Kind, und lebt hier bis zum Ende des Tests.
#[test]
fn a_new_meeting_starts_right_after_stop_even_if_a_forked_child_still_has_the_lock_file() {
    let w = World::new();
    let path = w.home.path().join("meeting.lock");
    let mut inherited = vec![];
    for round in 0..10 {
        let consent = json!({"confirmed": true, "by": "verbal"});
        let started = w.call("POST", "/api/meetings/start", json!({"mode": "text", "privacy": "local", "consent": consent}));
        assert!(started.is_ok(), "Runde {round}: Sperre hängt am Kindprozess: {started:?}");
        assert!(File::open(&path).unwrap().try_lock().is_err(), "Runde {round}: während des Meetings nicht gesperrt");
        let open = fs::read_dir("/proc/self/fd").unwrap().flatten().filter(|fd| fs::read_link(fd.path()).is_ok_and(|file| file == path));
        let mut open = open.map(|fd| fd.file_name().to_str().unwrap().parse().unwrap());
        let held = open.find(|fd| !inherited.iter().any(|old: &OwnedFd| old.as_raw_fd() == *fd)).unwrap();
        // SAFETY: Das laufende Meeting hält die Datei offen, bis `stop` sie unten schließt.
        inherited.push(unsafe { BorrowedFd::borrow_raw(held) }.try_clone_to_owned().unwrap());
        w.stop();
    }
}

#[test]
fn without_an_output_device_the_mic_records_alone_and_the_call_joins_when_it_appears() {
    let w = World::new();
    w.studio.set_output("auto_null", &["auto_null"]);
    let id = w.start("audio", "local");
    assert!(w.warning().contains("kein Ausgabegerät") && w.warning().contains("Das Mikrofon läuft weiter"), "{}", w.warning());
    assert_eq!(w.status().recording, [true, false]);
    w.play(MIC, &sound(MIC, 500));
    eventually("Pegel", || w.active()["micLevel"].as_f64().unwrap() > 0.1 || { w.studio.play(MIC, &sound(MIC, 20)); false });

    w.studio.set_output("kopfhoerer", &["kopfhoerer"]);
    eventually("Call-Ton kommt dazu", || w.status().recording == [true, true]);
    w.play(CALL, &sound(CALL, 500));
    eventually("Hinweis weg", || !w.warning().contains("Kein Call-Ton"));

    // Anderes Ausgabegerät: Die Spur zieht um, das alte Programm endet, das Mikrofon läuft durch
    eventually("beide offen", || w.studio.running(MIC).len() == 2 && w.studio.running(CALL).len() == 2);
    let (mic, call) = (w.studio.running(MIC), w.studio.running(CALL));
    w.studio.set_output("hdmi", &["kopfhoerer", "hdmi"]);
    eventually("Umzug", || w.studio.commands.lock().unwrap().last().unwrap().args.contains(&"--target=hdmi".into()));
    eventually("altes Programm weg", || w.studio.running(CALL).iter().all(|p| !call.contains(p)) && w.studio.running(CALL).len() == 2);
    assert_eq!(w.studio.running(MIC), mic, "das Mikrofon wurde unnötig neu geöffnet");
    w.play(CALL, &sound(CALL, 300));
    w.stop();
    w.studio.assert_all_ended("nach dem Stopp");
    let pcm = track(w.home.path(), &id, "system");
    assert_eq!(pcm.iter().filter(|s| origin(**s) == Some(CALL)).count() as u64, 800 * RATE / 1000);
    assert!(pcm.iter().all(|s| origin(*s) != Some(MIC)), "I4: Mikrofon in der Spur „Gegenüber“");
    let first = pcm.iter().position(|s| *s != 0).unwrap() as u64;
    assert!(first > RATE, "später Beginn steht an seiner Stelle auf der Zeitachse, nicht bei null: {first}");
}

#[test]
fn a_muted_microphone_warns_after_1200_ms_and_recovers() {
    let w = World::new();
    w.start("text", "standard");
    // Vor dem letzten Ton gemessen: Er kommt frühestens jetzt an
    let muted = Instant::now();
    w.play(MIC, &sound(MIC, 100));
    // Stummgeschaltet liefert PipeWire weiter Daten, nur lauter Nullen
    while w.warning().is_empty() {
        assert!(muted.elapsed() < Duration::from_secs(4), "I5: keine Warnung");
        w.studio.play(MIC, &[0; 320]);
        std::thread::sleep(Duration::from_millis(20));
    }
    let after = muted.elapsed();
    assert!(after > Duration::from_millis(1_200) && after < Duration::from_secs(2), "I5: Warnung nach {after:?}");
    assert!(w.warning().starts_with("Mikrofon ist stumm."), "{}", w.warning());
    // Danach nennt die Spurwarnung die Dauer, einmal und nicht doppelt
    while !w.warning().starts_with("Mikrofon ist seit") {
        assert!(muted.elapsed() < Duration::from_secs(4), "I5: {}", w.warning());
        w.studio.play(MIC, &[0; 320]);
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(w.warning().matches("stumm.").count(), 1, "{}", w.warning());
    w.play(MIC, &sound(MIC, 100));
    eventually("Warnung weg", || w.warning().is_empty());
}

/// Ein stiller Raum (−46 dBFS Rauschen) ist kein stummes Mikrofon, auch mit einzelnen Nullblöcken dazwischen
#[test]
fn room_noise_never_counts_as_a_muted_microphone() {
    let w = World::new();
    w.start("text", "standard");
    let noise: Vec<i16> = (0..320).map(|i| if i % 2 == 0 { 164 } else { -164 }).collect();
    let started = Instant::now();
    let mut block = 0;
    while started.elapsed() < Duration::from_secs(3) {
        block += 1;
        w.studio.play(MIC, if block % 5 == 0 { &noise } else { &[0; 320] });
        assert!(!w.warning().contains("stumm"), "{}", w.warning());
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn an_unplugged_or_hanging_recorder_is_replaced_and_the_mic_setting_is_respected() {
    let w = World::new();
    w.studio.desk.lock().unwrap().sources = vec![("headset", true), ("mikrofon", false), ("studio", false)];
    w.studio.desk.lock().unwrap().default_source = "headset".into();
    let target = || w.studio.commands.lock().unwrap().iter().rev().find(|c| !c.args.join(" ").contains("capture.sink")).unwrap().args.iter().find_map(|a| a.strip_prefix("--target=").map(str::to_string)).unwrap();
    w.config(json!({"avoid-bluetooth-mic": true}));
    w.start("text", "local");
    assert_eq!(target(), "mikrofon", "Bluetooth ist abgewählt, auch wenn es der Standard ist");
    eventually("Mikrofon offen", || w.studio.running(MIC).len() == 2);
    let old = w.studio.running(MIC);
    w.studio.unplug(MIC);
    eventually("Hinweis", || w.warning().starts_with("Mikrofon wurde getrennt"));
    eventually("neu geöffnet", || w.studio.running(MIC).len() == 2 && w.studio.running(MIC).iter().all(|p| !old.contains(p)));
    w.play(MIC, &sound(MIC, 100));
    eventually("Hinweis weg", || !w.warning().contains("getrennt"));
    // Im laufenden Meeting ein anderes Mikrofon wählen
    w.config(json!({"avoid-bluetooth-mic": true, "mic": "studio"}));
    eventually("Wechsel", || target() == "studio");
    eventually("genau ein Mikrofon offen", || w.studio.running(MIC).len() == 2);
    // Programm läuft, liefert aber nichts: Tell startet es neu
    let silent = w.studio.running(MIC);
    eventually("neu gestartet", || w.studio.running(MIC).len() == 2 && w.studio.running(MIC) != silent);
    // Nur noch das abgewählte Bluetooth-Mikrofon da: lieber keins als dieses
    w.studio.set_output("", &[]);
    w.studio.desk.lock().unwrap().sources = vec![("headset", true)];
    eventually("Hinweis auf Bluetooth", || w.warning().starts_with("Mikrofon fehlt: Es gibt nur Bluetooth"));
    eventually("beide zu", || w.studio.running(MIC).is_empty() && w.studio.running(CALL).is_empty());
    assert!(w.warning().contains("Kein Call-Ton") && !w.warning().contains("läuft weiter"), "ohne Mikrofon läuft nichts weiter: {}", w.warning());
}

#[test]
fn both_recorders_name_the_monitor_so_that_the_mic_never_lands_in_the_call_track() {
    for (tools, program) in [(TOOLS, "pw-record"), (&["pactl", "parec"], "parec")] {
        let w = World::with(false, tools, Model { missing: None, slow: Duration::ZERO });
        let id = w.start("audio", "local");
        w.play(MIC, &sound(MIC, 700));
        w.play(CALL, &sound(CALL, 400));
        w.stop();
        assert_track(w.home.path(), &id, MIC, 700 * 16);
        assert_track(w.home.path(), &id, CALL, 400 * 16);
        for c in w.studio.commands.lock().unwrap().iter() {
            assert_eq!(c.program, program);
            assert!(c.args.join(" ").contains("node.dont-fallback=true"), "springt auf eine andere Quelle: {c:?}");
        }
    }
    // Ohne `pw-record --raw` und `parec` bleibt `arecord`: das kann nur das Mikrofon
    let w = World::with(false, &["pactl", "arecord"], Model { missing: None, slow: Duration::ZERO });
    w.start("text", "local");
    assert_eq!(w.status().recording, [true, false]);
    assert!(w.warning().contains("pulseaudio-utils"), "{}", w.warning());
}

/// Mit echter Uhr: Ein Gerätewechsel in der Pause öffnet kein Mikrofon, das Fortsetzen nimmt dann gleich das richtige Gerät,
/// und in der Datei liegt nur, was außerhalb der Pause gesagt wurde.
#[test]
fn a_pause_keeps_the_microphone_closed_and_resumes_into_the_same_recording() {
    let w = World::new();
    w.studio.set_output("", &[]);
    let id = w.start("audio", "local");
    w.play(MIC, &sound(MIC, 400));
    w.call("POST", "/api/meetings/pause", json!({})).unwrap();
    w.studio.assert_all_ended("in der Pause");
    w.studio.set_output("boxen", &["boxen"]); // die Geräteprüfung sieht das nach spätestens 2 s
    std::thread::sleep(Duration::from_millis(4_500));
    w.studio.assert_all_ended("nach der Geräteprüfung in der Pause");
    w.call("POST", "/api/meetings/resume", json!({})).unwrap();
    w.play(MIC, &sound(MIC, 300));
    w.play(CALL, &sound(CALL, 300));
    w.stop();
    assert_track(w.home.path(), &id, MIC, 700 * 16);
    assert_track(w.home.path(), &id, CALL, 300 * 16);
    let m = MeetingStore::new(w.home.path()).get_optional(&id).unwrap().unwrap();
    assert!(m.duration_sec < 3., "Dauer mit Pause: {}", m.duration_sec);
    assert!(track(w.home.path(), &id, "mic").len() < 3 * 16_000, "Pause in der Aufnahme");
    let pause = m.markers[1].ts_sec - m.markers[0].ts_sec;
    // Die Attrappe liefert beim Fortsetzen nichts von selbst: Tell wartet die volle Sekunde, bevor die Spur als offen gilt.
    assert!((4.4..7.).contains(&pause), "Pause auf der Zeitachse: {pause}");
    // Eine Notiz nach dem Ende hängt am Ende der Zeitachse, nicht mitten in der Pause.
    let detail = w.call("GET", &format!("/api/meetings/{id}"), json!({})).unwrap();
    assert!((detail["meeting"]["endSec"].as_f64().unwrap() - m.duration_sec - pause).abs() < 1e-6, "{detail}");
}

/// Ohne ein einziges Gerät bleibt das Meeting pausiert, auch wenn danach wieder eins da ist: Erst der nächste Klick nimmt auf.
#[test]
fn a_resume_without_any_device_fails_stays_paused_and_works_later() {
    let w = World::new();
    let id = w.start("audio", "local");
    w.play(MIC, &sound(MIC, 300));
    let paused = w.call("POST", "/api/meetings/pause", json!({})).unwrap()["active"].clone();
    w.studio.set_output("", &[]);
    w.studio.desk.lock().unwrap().sources = vec![];
    let (_, message) = w.call("POST", "/api/meetings/resume", json!({})).unwrap_err();
    assert!(message.contains("bleibt pausiert") && message.contains("Mikrofon fehlt"), "{message}");
    w.studio.set_output("boxen", &["boxen"]);
    w.studio.desk.lock().unwrap().sources = vec![("mikrofon", false)];
    std::thread::sleep(Duration::from_millis(4_500)); // zwei Geräteprüfungen
    w.studio.assert_all_ended("nach gescheitertem Fortsetzen");
    let active = w.active();
    assert_eq!((&active["paused"], &active["elapsedSec"], &active["status"]), (&json!(true), &paused["elapsedSec"], &json!("Pausiert")), "{active}");
    assert_eq!(w.call("POST", "/api/meetings/resume", json!({})).unwrap()["active"]["paused"], false);
    w.play(MIC, &sound(MIC, 300));
    w.stop();
    assert_track(w.home.path(), &id, MIC, 600 * 16);
}

/// Beide Aufnahmeprogramme starten, kommen aber nicht ans Gerät und enden sofort. Das ist keine offene Spur.
#[test]
fn a_resume_whose_recorders_die_at_the_device_stays_paused_and_works_later() {
    let w = World::new();
    let id = w.start("audio", "local");
    w.play(MIC, &sound(MIC, 300));
    let paused = w.call("POST", "/api/meetings/pause", json!({})).unwrap()["active"].clone();
    w.studio.refuse([true, true]);
    let (_, message) = w.call("POST", "/api/meetings/resume", json!({})).unwrap_err();
    assert!(message.contains("bleibt pausiert") && message.contains("Mikrofon geht nicht auf") && message.contains("Call-Ton geht nicht auf"), "{message}");
    w.studio.refuse([false, false]);
    let tried = w.studio.commands.lock().unwrap().len();
    std::thread::sleep(Duration::from_millis(4_500)); // zwei Geräteprüfungen
    assert_eq!(w.studio.commands.lock().unwrap().len(), tried, "Geräteprüfung öffnet in der Pause eine Spur");
    let active = w.active();
    assert_eq!((&active["paused"], &active["elapsedSec"], &active["status"]), (&json!(true), &paused["elapsedSec"], &json!("Pausiert")), "{active}");

    // Der Call-Ton allein genügt: Das Meeting läuft weiter und nennt das Mikrofon
    w.studio.refuse([true, false]);
    assert_eq!(w.call("POST", "/api/meetings/resume", json!({})).unwrap()["active"]["paused"], false);
    eventually("Hinweis auf das Mikrofon", || w.warning().starts_with("Mikrofon geht nicht auf"));
    w.play(CALL, &sound(CALL, 300));
    w.studio.refuse([false, false]);
    eventually("Mikrofon kommt dazu", || w.status().recording == [true, true]);
    w.play(MIC, &sound(MIC, 300));
    w.stop();
    assert_track(w.home.path(), &id, MIC, 600 * 16);
    assert_track(w.home.path(), &id, CALL, 300 * 16);
}

/// Das Ende ist der Klick auf „Stoppen“, auch wenn das Modell danach noch lädt.
#[test]
fn stopping_in_a_pause_ends_at_the_click_and_keeps_late_notes_inside() {
    let w = World::with(false, TOOLS, Model { missing: None, slow: Duration::from_secs(6) });
    let id = w.start("text", "local");
    w.play(MIC, &sound(MIC, 500));
    w.call("POST", "/api/meetings/pause", json!({})).unwrap();
    std::thread::sleep(Duration::from_millis(1_500));
    w.call("PUT", &format!("/api/meetings/{id}/notes"), json!({"noteId": "n1", "text": "Angebot bis Freitag", "anchorSec": 1.4})).unwrap();
    let meeting = w.stop()["meeting"].clone();
    let (duration, end) = (meeting["durationSec"].as_f64().unwrap(), meeting["endSec"].as_f64().unwrap());
    assert!(end >= duration + 1.5 && end < 5., "Dauer {duration}, Ende {end}");
}

#[test]
fn text_only_waits_for_a_loading_model_with_the_mic_closed_and_refuses_without_one() {
    let w = World::with(false, TOOLS, Model { missing: None, slow: Duration::from_secs(3) });
    let id = w.start("text", "local");
    w.play(MIC, &sound(MIC, 1_500));
    std::thread::scope(|s| {
        let stop = s.spawn(|| w.stop());
        eventually("Mikrofon zu", || w.studio.running(MIC).is_empty());
        assert!(!stop.is_finished(), "das Mikrofon ist zu, bevor das Modell geladen ist");
        let done = stop.join().unwrap();
        assert!(done["meeting"]["segments"][0]["text"].as_str().unwrap().starts_with("Mikrofon:"), "{done}");
    });
    assert!(audio_files(w.home.path()).is_empty(), "I2");
    assert_eq!(w.call("GET", &format!("/api/meetings/{id}"), json!({})).unwrap()["meeting"]["privacy"], "local");

    let w = World::with(false, TOOLS, Model { missing: Some("Das Sprachmodell fehlt.".into()), slow: Duration::ZERO });
    let consent = json!({"confirmed": true, "by": "chat"});
    let (_, message) = w.call("POST", "/api/meetings/start", json!({"mode": "text", "privacy": "local", "consent": consent})).unwrap_err();
    assert!(message.contains("Sprachmodell fehlt") && message.contains("Nur Text"), "{message}");
    assert!(w.studio.commands.lock().unwrap().is_empty(), "das Mikrofon war offen");
    // Mit Audio geht nichts verloren: aufnehmen und sagen, was fehlt
    let id = w.start("audio", "local");
    w.play(MIC, &sound(MIC, 300));
    eventually("Hinweis", || w.warning().contains("Sprachmodell fehlt"));
    w.stop();
    assert_track(w.home.path(), &id, MIC, 300 * 16);
}

#[test]
fn local_and_customer_meetings_stay_invisible_for_agents_and_webhooks() {
    struct Bare;
    impl Platform for Bare {
        fn status(&self) -> Value {
            json!({})
        }
    }
    let mut w = World::new();
    let home = w.home.path().to_path_buf();
    let secrets = home.join("webhook-secrets");
    fs::create_dir_all(&secrets).unwrap();
    fs::write(secrets.join("ep"), "0123456789abcdef0123").unwrap();
    fs::set_permissions(secrets.join("ep"), fs::Permissions::from_mode(0o600)).unwrap();
    let events = ["meeting.started", "meeting.completed", "meeting.failed", "transcript.ready"];
    // Ein Ziel, an dem niemand antwortet: Die Outbox zeigt, was hinausginge
    let dead = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let hooks = json!({"schema": 1, "source_device": "test", "endpoints": [{"id": "ep", "url": format!("http://{dead}/"), "events": events, "payload_mode": "inline", "enabled": true, "secret_ref": "ep"}]});
    fs::write(home.join("webhooks.json"), hooks.to_string()).unwrap();

    let app = App::new(&home, Arc::new(Bare), Extensions { meetings: Some(Arc::new(w.ext.take().unwrap())), ..Default::default() });
    let server = Server::start_on(app, Port::Exact(0)).unwrap();
    let window = |method: &str, path: &str, body: Value| http(server.port, method, path, &[("X-Tell-Token", server.token())], &body);
    let record = |privacy: &str| {
        let body = json!({"mode": "text", "privacy": privacy, "title": format!("Titel-{privacy}"), "consent": {"confirmed": true, "by": "invitation"}});
        let id = window("POST", "/api/meetings/start", body).json()["active"]["id"].as_str().unwrap().to_string();
        w.play(MIC, &sound(MIC, 400));
        assert_eq!(window("POST", "/api/meetings/stop", json!({})).code, 200);
        id
    };
    // Ein laufendes Meeting meldet sich nur bei offenem Bereich, das lokale trotzdem nie
    fs::write(home.join("mcp-access.json"), json!({"areas": {"meetings": "on"}}).to_string()).unwrap();
    let (local, open) = (record("local"), record("standard"));
    // POINT und Kunde kommen als Profil im Journal, etwa vom Mac
    let journal = |id: &str| home.join("data/meetings").join(format!("{id}.json"));
    let labelled = ["point", "kunde"].map(|profile| {
        let mut m: Value = serde_json::from_slice(&fs::read(journal(&open)).unwrap()).unwrap();
        let id = format!("{open}-{profile}");
        (m["id"], m["sync_profile"], m["title"]) = (json!(id), json!(profile), json!(format!("Titel-{profile}")));
        fs::write(journal(&id), m.to_string()).unwrap();
        id
    });
    let hidden = [vec![local.clone()], labelled.to_vec()].concat();
    // Selbst eine Freigabe in der Datei öffnet sie nicht
    let shared: Vec<&String> = hidden.iter().chain([&open]).collect();
    fs::write(home.join("mcp-access.json"), json!({"sharedMeetings": shared}).to_string()).unwrap();
    assert_eq!(window("POST", "/api/mcp/access", json!({"meetingId": local, "shared": true})).code, 403);

    let scopes: Vec<Value> = window("GET", "/api/agents", Value::Null).json()["scopes"].as_array().unwrap().iter().map(|s| s["id"].clone()).collect();
    let token = window("POST", "/api/agents/tokens", json!({"name": "Test", "scopes": scopes})).json()["token"].as_str().unwrap().to_string();
    let bearer = format!("Bearer {token}");
    let agent = |method: &str, path: &str, body: Value| http(server.port, method, path, &[("Authorization", &bearer)], &body);
    let rpc = |method: &str, params: Value| agent("POST", "/mcp", json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})).body;
    let seen = [
        agent("GET", "/v1/meetings", Value::Null).body,
        rpc("resources/list", json!({})),
        rpc("resources/read", json!({"uri": "tell://meetings"})),
        rpc("tools/call", json!({"name": "list_meetings", "arguments": {}})),
    ];
    assert!(seen[0].contains(&open), "Gegenprobe: das freigegebene Standard-Meeting ist sichtbar: {}", seen[0]);
    for id in &hidden {
        assert_eq!(window("POST", &format!("/api/meetings/{id}/privacy"), json!({"privacy": "standard"})).code, 403, "I6");
        assert_eq!(agent("GET", &format!("/v1/meetings/{id}"), Value::Null).code, 404, "I6: {id}");
        let read = rpc("resources/read", json!({"uri": format!("tell://meetings/{id}")}));
        let title = format!("Titel-{}", id.rsplit('-').next().filter(|p| ["point", "kunde"].contains(p)).unwrap_or("local"));
        assert!(!read.contains(&title), "I6: {read}");
        for body in &seen {
            assert!(!body.replace(&format!("{id}-"), "").contains(&format!("\"{id}\"")) && !body.contains(&title), "I6: {id} sichtbar: {body}");
        }
    }
    let outbox = fs::read_to_string(home.join("data/webhooks-outbox.json")).unwrap();
    assert!(outbox.contains(&open), "Gegenprobe: das Standard-Meeting löst Ereignisse aus");
    assert!(!outbox.contains(&local) && !outbox.contains("Titel-local"), "I6: lokales Meeting in der Outbox");
}

// MARK: Die fertige Binärdatei

/// `tell ui` mit Attrappen im PATH: Einverständnis über HTTP, zwei Fenster, und nach einem harten Ende kein offenes Mikrofon
#[test]
fn the_binary_demands_consent_records_once_per_home_and_leaves_no_recorder_after_sigkill() {
    use std::io::{BufRead, BufReader};
    let tmp = tempfile::tempdir().unwrap();
    let at = |name: &str| tmp.path().join(name);
    for dir in ["bin", "home", "tell", "run"] {
        fs::create_dir(at(dir)).unwrap();
    }
    let tool = |name: &str, script: &str| {
        fs::write(at("bin").join(name), format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(at("bin").join(name), fs::Permissions::from_mode(0o755)).unwrap();
    };
    tool("pactl", r#"case "$*" in get-default-sink) echo boxen;; get-default-source) echo mikrofon;; "list short sources") printf '1\tmikrofon\n2\tboxen.monitor\n';; *) if [ "$LC_ALL" = C ]; then printf 'Source #1\n\tName: mikrofon\n\tMonitor of Sink: n/a\n'; else printf 'Quelle #1\n\tName: mikrofon\n\tMonitor von Senke: n/a\n'; fi;; esac"#);
    // Startskript OHNE exec (forkt stillen Enkel): prüft, dass auch der Enkel bei SIGKILL auf Tell endet
    tool("pw-record", r#"[ "$1" = --help ] && { echo --raw; exit; }; /bin/sleep 600 & echo "$$ $!" >> "$PIDS"; wait"#);
    let ui = || {
        let mut c = Command::new(env!("CARGO_BIN_EXE_tell"));
        c.args(["ui", "--json", "--no-open", "--port", "0"]).env_clear().stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        c.env("HOME", at("home")).env("TELL_HOME", at("tell")).env("XDG_RUNTIME_DIR", at("run")).env("PATH", at("bin")).env("PIDS", at("pids")).env("LC_ALL", "de_DE.UTF-8");
        let mut child = c.spawn().unwrap();
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let (mut text, mut info) = (String::new(), None);
        while info.is_none() && out.read_line(&mut text).unwrap() > 0 {
            info = serde_json::from_str::<Value>(&text).ok();
        }
        (child, info.unwrap())
    };
    let req = |info: &Value, method: &str, path: &str, body: Value| http(info["port"].as_u64().unwrap() as u16, method, path, &[("X-Tell-Token", info["token"].as_str().unwrap())], &body);
    let post = |info: &Value, path: &str, body: Value| req(info, "POST", path, body);
    let (mut one, first) = ui();
    let mut body = json!({"mode": "audio", "privacy": "local"});
    assert_eq!(post(&first, "/api/meetings/start", body.clone()).code, 400, "I1");
    assert!(!at("pids").exists(), "I1: Mikrofon ohne Einverständnis geöffnet");
    body["consent"] = json!({"confirmed": true, "by": "verbal"});
    let started = post(&first, "/api/meetings/start", body.clone());
    assert_eq!(started.code, 200, "{}", started.body);
    let recorders = || {
        fs::read_to_string(at("pids"))
            .unwrap_or_default()
            .split_whitespace()
            .map(|p| p.parse::<u32>().unwrap())
            .collect::<Vec<_>>()
    };
    eventually("beide Wrapper samt stillem Enkel laufen", || recorders().len() == 4);

    // Ein zweites Fenster stört die laufende Aufnahme nicht: kein zweites Mikrofon, kein „unterbrochen“, kein Löschen
    let (mut two, second) = ui();
    let refused = post(&second, "/api/meetings/start", body.clone());
    assert!(refused.code == 500 && refused.body.contains("anderen Tell-Fenster"), "{} {}", refused.code, refused.body);
    assert_eq!(recorders().len(), 4);
    let id = started.json()["active"]["id"].as_str().unwrap().to_string();
    assert_eq!(req(&second, "DELETE", &format!("/api/meetings/{id}"), Value::Null).code, 409, "zweites Fenster darf laufendes Meeting nicht löschen");
    assert_eq!(post(&second, &format!("/api/meetings/{id}/title"), json!({"title": "Fremd"})).code, 409, "zweites Fenster darf laufendes Meeting nicht ändern");
    let journal = || fs::read_to_string(at("tell/data/meetings").join(format!("{id}.json"))).unwrap();
    assert!(journal().contains("\"recording\""), "{}", journal());

    one.kill().unwrap(); // SIGKILL: kein Aufräumen in Tell selbst
    one.wait().unwrap();
    eventually("Wrapper und stille Enkel enden mit Tell", || !recorders().iter().any(alive));
    // Der nächste Start vermerkt das Meeting als unterbrochen und darf wieder aufnehmen und löschen
    two.kill().unwrap();
    two.wait().unwrap();
    let (mut three, third) = ui();
    assert!(journal().contains("failed_retryable"), "{}", journal());
    assert_eq!(req(&third, "DELETE", &format!("/api/meetings/{id}"), Value::Null).code, 200, "beendetes Meeting darf gelöscht werden");
    assert_eq!(post(&third, "/api/meetings/start", body).code, 200);
    let stopped = post(&third, "/api/meetings/stop", json!({}));
    assert_eq!(stopped.code, 200, "{}", stopped.body);
    assert!(!recorders().iter().any(alive), "I3: nach dem Stopp läuft noch ein Programm");
    three.kill().unwrap();
    three.wait().unwrap();
}

#[test]
fn pactl_uses_c_locale_even_on_german_systems() {
    use std::io;
    use tell_core::platform::{CommandRunner, RunOptions};
    struct GermanPactl;
    impl CommandRunner for GermanPactl {
        fn exists(&self, p: &str) -> bool {
            matches!(p, "pactl" | "pw-record")
        }
        fn run(&self, program: &str, args: &[&str], opts: &RunOptions) -> io::Result<CmdOutput> {
            let c_locale = opts.env.iter().any(|(k, v)| k == "LC_ALL" && v == "C");
            if program == "pw-record" {
                return Ok(CmdOutput::ok("--raw"));
            }
            Ok(match args {
                ["list", "sources"] if c_locale => CmdOutput::ok("Source #1\n\tName: usb-mic\n\tDescription: USB Mic\n\tMonitor of Sink: n/a\n"),
                ["list", "sources"] => CmdOutput::ok("Quelle #1\n\tName: usb-mic\n\tBeschreibung: USB Mic\n\tMonitor von Senke: n/a\n"),
                ["get-default-source"] => CmdOutput::ok("usb-mic\n"),
                ["get-default-sink"] => CmdOutput::ok("speaker\n"),
                ["list", "short", "sources"] => CmdOutput::ok("1\tusb-mic\tPipeWire\n2\tspeaker.monitor\tPipeWire\n"),
                _ => CmdOutput::fail(1, "unbekannt"),
            })
        }
    }
    let tmp = tempfile::tempdir().unwrap();
    let runner: Arc<dyn CommandRunner> = Arc::new(GermanPactl);
    let cfg = tell_core::config::Config::load(&tmp.path().join("config.json"));
    let planned = tell_linux::linux_capture::plan(&runner, &cfg);
    let mic = planned.mic.expect("Mikrofon trotz deutscher Umgebung erwartet");
    assert!(mic.args.iter().any(|a| a.contains("usb-mic")), "{:?}", mic.args);
    let sys = planned.system.expect("Call-Ton erwartet");
    assert!(sys.args.iter().any(|a| a.contains("speaker")), "{:?}", sys.args);
}

#[test]
fn early_exiting_wrapper_cannot_orphan_a_background_grandchild_and_unreadable_lock_fails_closed() {
    use std::io::{BufRead, BufReader};
    let tmp = tempfile::tempdir().unwrap();
    let at = |name: &str| tmp.path().join(name);
    for dir in ["bin", "home", "tell", "run"] {
        fs::create_dir(at(dir)).unwrap();
    }
    let tool = |name: &str, script: &str| {
        fs::write(at("bin").join(name), format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(at("bin").join(name), fs::Permissions::from_mode(0o755)).unwrap();
    };
    tool("pactl", r#"case "$*" in get-default-sink) echo boxen;; get-default-source) echo mikrofon;; "list short sources") printf '1\tmikrofon\n2\tboxen.monitor\n';; *) printf 'Source #1\n\tName: mikrofon\n\tMonitor of Sink: n/a\n';; esac"#);
    // Wrapper startet stillen Enkel im Hintergrund und beendet sich sofort (ohne `wait`)
    tool("pw-record", r#"[ "$1" = --help ] && { echo --raw; exit; }; /bin/sleep 600 & echo "$!" >> "$PIDS""#);
    let mut c = Command::new(env!("CARGO_BIN_EXE_tell"));
    c.args(["ui", "--json", "--no-open", "--port", "0"]).env_clear().stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    c.env("HOME", at("home")).env("TELL_HOME", at("tell")).env("XDG_RUNTIME_DIR", at("run")).env("PATH", at("bin")).env("PIDS", at("pids"));
    let mut child = c.spawn().unwrap();
    let mut out = BufReader::new(child.stdout.take().unwrap());
    let (mut text, mut info) = (String::new(), None);
    while info.is_none() && out.read_line(&mut text).unwrap() > 0 {
        info = serde_json::from_str::<Value>(&text).ok();
    }
    let info = info.unwrap();
    let req = |method: &str, path: &str, body: Value| http(info["port"].as_u64().unwrap() as u16, method, path, &[("X-Tell-Token", info["token"].as_str().unwrap())], &body);
    let started = req("POST", "/api/meetings/start", json!({"mode": "audio", "privacy": "local", "consent": {"confirmed": true, "by": "verbal"}}));
    assert_eq!(started.code, 200, "{}", started.body);
    let id = started.json()["active"]["id"].as_str().unwrap().to_string();
    let pids = || fs::read_to_string(at("pids")).unwrap_or_default().split_whitespace().map(|p| p.parse::<u32>().unwrap()).collect::<Vec<_>>();
    eventually("Enkel wurde gestartet", || !pids().is_empty());
    eventually("Wächter tötet verwaisten Hintergrund-Enkel sofort", || !pids().iter().any(alive));
    assert_eq!(req("POST", "/api/meetings/stop", json!({})).code, 200);

    // Unlesbare Sperrdatei (0000): fremdes Löschen scheitert fail-closed mit 409
    let lock_path = at("tell/meeting.lock");
    fs::set_permissions(&lock_path, fs::Permissions::from_mode(0o000)).unwrap();
    assert_eq!(req("DELETE", &format!("/api/meetings/{id}"), Value::Null).code, 409, "unlesbare Sperre muss fail-closed blockieren");
    fs::set_permissions(&lock_path, fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(req("DELETE", &format!("/api/meetings/{id}"), Value::Null).code, 200);
    child.kill().unwrap();
    child.wait().unwrap();
}
