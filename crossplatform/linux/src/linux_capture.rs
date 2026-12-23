//! Meeting-Aufnahme unter Linux: Mikrofon und Call-Ton (Monitor des Standard-Ausgabegeräts) gleichzeitig, je 16 kHz mono,
//! über `pw-record` oder `parec`.
//!
//! Der Aufnahme-Thread besitzt die [`MeetingSession`] und beide Aufnahmeprogramme allein. Zusagen:
//!
//! - **Kein Mikrofon bleibt offen.** Jedes Programm steckt in einem [`Track`]; sein `Drop` beendet die ganze Prozessgruppe und
//!   holt sie ab, auch bei Fehler oder Panik. Stirbt Tell selbst, beendet der Kernel die Programme (`PR_SET_PDEATHSIG`).
//! - **Keine Spur nimmt heimlich etwas anderes auf.** PipeWire verbindet eine Aufnahme mit unbekanntem oder verschwundenem Ziel
//!   sonst still mit der Standardquelle: In der Spur „Gegenüber“ läge das Mikrofon. Darum `node.dont-fallback`.
//! - **Fehlt der Call-Ton, läuft das Mikrofon weiter** und die Oberfläche sagt, warum. Alle 2 s wird neu geprüft.

use std::{
    io::{self, Read},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex, PoisonError,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use tell_core::{
    asr::SharedEngine,
    config::Config,
    home::Paths,
    platform::{
        choose_mic,
        linux::source_fingerprint,
        mic::{capture_command, CaptureCommand},
        parec_args, CommandRunner, MicError, MicSource, PactlMicSource, RunOptions,
    },
};
use tell_desktop::meetings::{Meeting, MeetingSession, Speaker, SAMPLE_RATE};

const TICK: Duration = Duration::from_millis(20);
const DEVICE_CHECK: Duration = Duration::from_secs(2);
const LEVEL_HOLD: Duration = Duration::from_millis(150);
/// Ein Programm, das läuft, aber so lange nichts liefert, hängt: neu starten
const STALLED: Duration = Duration::from_secs(5);
/// Kleinere Abweichungen sind Schwankungen beim Lesen, keine Lücke in der Aufnahme
const JITTER: u64 = SAMPLE_RATE as u64 / 4;

const NO_SINK: &str = "Kein Call-Ton: Es gibt gerade kein Ausgabegerät. Tell nimmt ihn dazu, sobald eins da ist.";
const NO_TOOL: &str = "Kein Call-Ton: Dafür fehlt `parec` (Paket pulseaudio-utils) oder ein neueres `pw-record`.";
const NO_ANSWER: &str = "Kein Call-Ton: Der Tondienst antwortet nicht. Tell versucht es weiter.";

/// Zugang zum Ton des Rechners: Abfragen (`pactl`) und Start der Aufnahmeprogramme
#[derive(Clone)]
pub struct Audio {
    pub runner: Arc<dyn CommandRunner>,
    pub launch: Arc<dyn Fn(&CaptureCommand) -> Command + Send + Sync>,
}

impl Audio {
    pub fn system(runner: Arc<dyn CommandRunner>) -> Self {
        let launch = |c: &CaptureCommand| {
            let mut command = Command::new(c.program);
            command.args(&c.args);
            command
        };
        Self { runner, launch: Arc::new(launch) }
    }
}

// MARK: Welche Geräte?

/// Warum eine Spur nicht geht
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unavailable {
    pub notice: String,
    /// Sicher weg oder abgewählt: eine laufende Aufnahme endet. Sonst (Abfrage gescheitert) läuft sie weiter.
    pub certain: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plan {
    pub mic: Result<CaptureCommand, Unavailable>,
    pub system: Result<CaptureCommand, Unavailable>,
}

/// Erzwingt englische Ausgaben bei `pactl` (`Source #`, `Monitor of Sink:`), auch auf deutschsprachigen Linux-Systemen.
struct CLocale(Arc<dyn CommandRunner>);

impl CommandRunner for CLocale {
    fn run(&self, program: &str, args: &[&str], opts: &RunOptions) -> io::Result<tell_core::platform::CmdOutput> {
        let mut opts = opts.clone();
        opts.env.push(("LC_ALL".into(), "C".into()));
        opts.env.push(("LANG".into(), "C".into()));
        self.0.run(program, args, &opts)
    }
    fn exists(&self, program: &str) -> bool {
        self.0.exists(program)
    }
}

/// Mikrofon wie beim Diktat (Auswahl, sonst Standard, Bluetooth nur wenn erlaubt) und Monitor des Standard-Ausgabegeräts
pub fn plan(runner: &Arc<dyn CommandRunner>, config: &Config) -> Plan {
    let locale: Arc<dyn CommandRunner> = Arc::new(CLocale(runner.clone()));
    Plan { mic: mic_command(&locale, config), system: system_command(&*locale) }
}

fn mic_command(runner: &Arc<dyn CommandRunner>, config: &Config) -> Result<CaptureCommand, Unavailable> {
    let refused = |e: MicError| Unavailable { certain: matches!(e, MicError::NoDevice | MicError::OnlyBluetooth), notice: mic_notice(&e) };
    if !runner.exists("pactl") {
        // Wie beim Diktat: ohne `pactl` nimmt das Programm die Standardquelle
        return capture_command(&**runner, None).map_err(refused);
    }
    let devices = PactlMicSource::new(runner.clone()).list().map_err(refused)?;
    let mic = choose_mic(&devices, Some(&config.string("mic")), config.bool("avoid-bluetooth-mic")).map_err(refused)?;
    capture_command(&**runner, Some(&mic.id)).map(|c| with_properties(c, PINNED)).map_err(refused)
}

fn mic_notice(e: &MicError) -> String {
    match e {
        MicError::NoDevice => "Mikrofon fehlt: Tell findet keins und nimmt es dazu, sobald eins angeschlossen ist.".into(),
        MicError::OnlyBluetooth => "Mikrofon fehlt: Es gibt nur Bluetooth-Mikrofone, und die sind abgewählt. `tell mic set` wählt eins ausdrücklich.".into(),
        MicError::ToolMissing(tool) => format!("Mikrofon geht nicht auf: Es fehlt {tool}."),
        _ => "Mikrofon lässt sich gerade nicht abfragen. Tell versucht es weiter.".into(),
    }
}

/// Name des Standard-Ausgabegeräts, wenn es wirklich eins mit Monitor ist. `auto_null` ist PipeWires Platzhalter ohne Gerät.
fn default_sink(runner: &dyn CommandRunner) -> Result<String, Unavailable> {
    let ask = |args: &[&str]| {
        let out = runner.run("pactl", args, &RunOptions::default()).ok().filter(|o| o.success());
        out.map(|o| o.stdout_str()).ok_or_else(|| Unavailable { notice: NO_ANSWER.into(), certain: false })
    };
    let sink = ask(&["get-default-sink"])?.trim().to_string();
    let monitor = format!("{sink}.monitor");
    let real = !sink.is_empty() && !sink.starts_with('@') && sink != "auto_null";
    if real && ask(&["list", "short", "sources"])?.lines().any(|l| l.split('\t').nth(1) == Some(monitor.as_str())) {
        return Ok(sink);
    }
    Err(Unavailable { notice: NO_SINK.into(), certain: true })
}

fn system_command(runner: &dyn CommandRunner) -> Result<CaptureCommand, Unavailable> {
    let sink = if runner.exists("pactl") { Some(default_sink(runner)?) } else { None };
    // `pw-record` nimmt den Monitor nur mit `stream.capture.sink` und dem Namen des Ausgabegeräts auf. `<sink>.monitor` kennt es
    // nicht. Ohne Namen folgt es dem Standardgerät.
    match capture_command(runner, sink.as_deref()) {
        Ok(c) if c.program == "pw-record" => return Ok(with_properties(c, if sink.is_some() { MONITOR_PINNED } else { MONITOR })),
        _ if runner.exists("parec") => {}
        _ => return Err(Unavailable { notice: NO_TOOL.into(), certain: true }),
    }
    let monitor = sink.map_or("@DEFAULT_MONITOR@".into(), |s| format!("{s}.monitor"));
    Ok(with_properties(CaptureCommand { program: "parec", args: parec_args(Some(&monitor)) }, PINNED))
}

/// An das genannte Gerät binden: verschwindet es, endet das Programm, statt auf eine andere Quelle zu springen
const PINNED: &[&str] = &["node.dont-fallback=true", "node.dont-reconnect=true"];
const MONITOR: &[&str] = &["stream.capture.sink=true"];
const MONITOR_PINNED: &[&str] = &["stream.capture.sink=true", "node.dont-fallback=true", "node.dont-reconnect=true"];

fn with_properties(mut c: CaptureCommand, properties: &[&str]) -> CaptureCommand {
    match c.program {
        "pw-record" => {
            let file = c.args.len() - 1; // `-` steht zuletzt
            c.args.splice(file..file, ["-P".to_string(), format!("{{ {} }}", properties.join(" "))]);
        }
        "parec" => c.args.extend(properties.iter().map(|p| format!("--property={p}"))),
        _ => {}
    }
    c
}

/// Billiger Vergleichswert: nur wenn er sich ändert (oder eine Spur fehlt), wird neu gewählt
fn fingerprint(runner: &Arc<dyn CommandRunner>, config: &Config) -> String {
    let locale = CLocale(runner.clone());
    let sink = locale.run("pactl", &["get-default-sink"], &RunOptions::default()).map(|o| o.stdout_str()).unwrap_or_default();
    format!("{:?}|{}|{}|{}", source_fingerprint(&locale), sink.trim(), config.string("mic"), config.bool("avoid-bluetooth-mic"))
}

fn load_config(home: &Path) -> Config {
    Config::load(&Paths::new(home).config())
}

// MARK: Ein Aufnahmeprogramm

enum Event {
    Pcm { speaker: Speaker, track: u64, at: Instant, pcm: Vec<i16> },
    Ended { speaker: Speaker, track: u64 },
    Plan(Plan),
    Command(SessionCommand, mpsc::SyncSender<Result<(), String>>),
}

enum SessionCommand {
    Mark(String),
    Note(Option<String>, String, f64),
}

struct Track {
    id: u64,
    command: CaptureCommand,
    child: Child,
    reader: Option<JoinHandle<()>>,
    /// Letzte Daten, anfangs der Start
    alive: Instant,
    heard: bool,
    ended: bool,
}

impl Track {
    fn open(audio: &Audio, speaker: Speaker, id: u64, command: &CaptureCommand, inbox: &mpsc::Sender<Event>) -> io::Result<Self> {
        let mut process = guard_command((audio.launch)(command));
        process.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).process_group(0);
        die_with_parent(&mut process);
        let child = process.spawn()?;
        // Ab hier räumt `Drop` auf, auch wenn der Lese-Thread nicht startet
        let mut track = Self { id, command: command.clone(), child, reader: None, alive: Instant::now(), heard: false, ended: false };
        let mut out = track.child.stdout.take().ok_or_else(|| io::Error::other("keine Ausgabe"))?;
        let inbox = inbox.clone();
        let read = move || {
            // Ein voller Pipe-Puffer am Stück: der Zeitpunkt gehört dann zur letzten Probe
            let mut buffer = vec![0u8; 64 << 10];
            let mut odd = 0;
            loop {
                let n = match out.read(&mut buffer[odd..]) {
                    Ok(0) => break,
                    Ok(n) => odd + n,
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                };
                let pcm: Vec<i16> = buffer[..n].as_chunks().0.iter().map(|b| i16::from_le_bytes(*b)).collect();
                odd = n % 2;
                buffer[0] = buffer[n - 1]; // nur bei `odd` von Belang
                if !pcm.is_empty() && inbox.send(Event::Pcm { speaker, track: id, at: Instant::now(), pcm }).is_err() {
                    break;
                }
            }
            let _ = inbox.send(Event::Ended { speaker, track: id });
        };
        track.reader = Some(thread::Builder::new().name("tell-meeting-read".into()).spawn(read)?);
        Ok(track)
    }

    /// Programm beenden, abholen und den Rest seiner Ausgabe einlesen. Danach ist seine Nummer frei: nie zweimal.
    fn end(&mut self) {
        if std::mem::replace(&mut self.ended, true) {
            return;
        }
        kill_group(self.child.id());
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

impl Drop for Track {
    fn drop(&mut self) {
        self.end();
    }
}

/// Die ganze Gruppe: Steckt `pw-record` in einem Startskript, hielte sonst dessen Kind das Mikrofon offen. Vor dem Abholen
/// aufrufen, solange gehört die Nummer sicher noch diesem Prozess.
fn kill_group(pid: u32) {
    extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    const SIGKILL: i32 = 9;
    // SAFETY: einfacher Systemaufruf ohne Zeiger; `pid` ist die Gruppe des eigenen, noch nicht abgeholten Kindes.
    unsafe { kill(-(pid as i32), SIGKILL) };
}

/// Hüllt das Aufnahmeprogramm in einen winzigen Gruppenwächter (`/bin/sh`), der bei `SIGTERM` (von `PR_SET_PDEATHSIG`
/// nach einem `SIGKILL` auf Tell) sofort die gesamte Prozessgruppe mit `SIGKILL` beendet — so überlebt auch ein
/// Enkelprozess hinter einem Startskript ohne `exec` nicht. Argumente laufen unverändert über `"$@"`.
#[cfg(target_os = "linux")]
fn guard_command(inner: Command) -> Command {
    let mut cmd = Command::new("/bin/sh");
    cmd.args(["-c", r#"trap 'kill -9 -$$' TERM; "$@" & pid=$!; wait "$pid"; kill -9 -$$"#, "_"]);
    cmd.arg(inner.get_program());
    cmd.args(inner.get_args());
    if let Some(dir) = inner.get_current_dir() {
        cmd.current_dir(dir);
    }
    for (k, v) in inner.get_envs() {
        match v {
            Some(val) => {
                cmd.env(k, val);
            }
            None => {
                cmd.env_remove(k);
            }
        }
    }
    cmd
}
#[cfg(not(target_os = "linux"))]
fn guard_command(inner: Command) -> Command {
    inner
}

/// Stirbt Tell (auch durch SIGKILL), weckt der Kernel den Gruppenwächter mit `SIGTERM`, der sofort `kill -9 -$$` an die
/// gesamte Prozessgruppe schickt. Hängt am startenden Thread: Der Aufnahme-Thread lebt länger als jede Spur.
#[cfg(target_os = "linux")]
fn die_with_parent(command: &mut Command) {
    extern "C" {
        fn prctl(option: i32, ...) -> i32;
        fn getppid() -> i32;
    }
    const PR_SET_PDEATHSIG: i32 = 1;
    const SIGTERM: std::ffi::c_ulong = 15;
    let parent = std::process::id() as i32;
    // SAFETY: zwischen fork und exec nur async-signal-sichere Systemaufrufe, keine Speicheranforderung.
    unsafe {
        command.pre_exec(move || {
            if prctl(PR_SET_PDEATHSIG, SIGTERM) != 0 {
                return Err(io::Error::last_os_error());
            }
            // Tell starb schon davor: dann käme das Signal nie
            if getppid() != parent {
                return Err(io::Error::from_raw_os_error(3));
            }
            Ok(())
        });
    }
}
#[cfg(not(target_os = "linux"))]
fn die_with_parent(_: &mut Command) {}

// MARK: Beide Spuren

/// Eine Spur mit ihrem Hinweis. Der Hinweis bleibt, bis wieder Ton ankommt.
struct Lane {
    speaker: Speaker,
    track: Option<Track>,
    notice: Option<String>,
}

impl Lane {
    fn new(speaker: Speaker) -> Self {
        Self { speaker, track: None, notice: None }
    }
    fn lost(&mut self, why: &str) {
        self.track = None;
        self.notice = Some(match self.speaker {
            Speaker::Du => format!("Mikrofon {why} Tell verbindet neu, sobald es wieder da ist."),
            Speaker::Gegenüber => format!("Call-Ton {why} Tell verbindet neu."),
        });
    }
    fn apply(&mut self, wanted: Result<CaptureCommand, Unavailable>, audio: &Audio, id: u64, inbox: &mpsc::Sender<Event>) {
        match wanted {
            Ok(command) if self.track.as_ref().is_some_and(|t| t.command == command) => {}
            Ok(command) => {
                self.track = None; // erst schließen, dann öffnen
                match Track::open(audio, self.speaker, id, &command, inbox) {
                    Ok(track) => self.track = Some(track),
                    Err(_) => self.lost("geht nicht auf."),
                }
            }
            Err(why) if why.certain || self.track.is_none() => {
                self.track = None;
                self.notice = Some(why.notice);
            }
            Err(_) => {}
        }
    }
    fn level(&self, level: f32) -> f32 {
        if self.track.as_ref().is_some_and(|t| t.heard && t.alive.elapsed() < LEVEL_HOLD) { level } else { 0. }
    }
}

/// Wo ein Block auf der gemeinsamen Zeitachse beginnt (in Proben). Beide Programme starten verschieden schnell und melden keine
/// Zeitstempel: Der erste Block einer Aufnahme richtet sich nach der Ankunft, danach zählen die Proben. Erst eine echte Lücke
/// (Gerät weg, Rechner überlastet) rückt den Block weiter, die Sitzung füllt sie mit Stille.
fn place(current: u64, arrived: u64, len: u64, first: bool) -> u64 {
    let start = arrived.saturating_sub(len);
    if start > current && (first || start - current > JITTER) { start } else { current }
}

#[derive(Debug, Clone, Default)]
pub struct CaptureStatus {
    pub mic_level: f32,
    pub sys_level: f32,
    pub warning: Option<String>,
    /// Aufgenommene Proben `[Mikrofon, Call-Ton]`, ohne aufgefüllte Lücken
    pub received: [u64; 2],
    /// Laufende Aufnahmeprogramme `[Mikrofon, Call-Ton]`
    pub recording: [bool; 2],
}

struct Recorder {
    audio: Audio,
    session: MeetingSession,
    origin: Instant,
    lanes: [Lane; 2],
    received: [u64; 2],
    tracks_opened: u64,
    inbox: mpsc::Sender<Event>,
    /// Eine Spur fehlt: Der Geräte-Thread wählt bei der nächsten Prüfung auch ohne Änderung neu
    missing: Arc<AtomicBool>,
    status: Arc<Mutex<CaptureStatus>>,
}

impl Recorder {
    fn apply(&mut self, plan: Plan) {
        for (lane, wanted) in self.lanes.iter_mut().zip([plan.mic, plan.system]) {
            self.tracks_opened += 1;
            lane.apply(wanted, &self.audio, self.tracks_opened, &self.inbox);
        }
    }

    /// Alles, was wartet, auf einmal: mehrere Blöcke einer Spur werden einer, sein Zeitpunkt ist der letzte
    fn handle(&mut self, events: impl Iterator<Item = Event>) {
        let mut heard: [Option<(u64, Instant, Vec<i16>)>; 2] = [None, None];
        for event in events {
            match event {
                Event::Pcm { speaker, track, at, pcm } => {
                    let i = index(speaker);
                    if self.lanes[i].track.as_ref().is_none_or(|t| t.id != track) {
                        continue; // Rest einer schon ersetzten Aufnahme
                    }
                    match &mut heard[i] {
                        Some((id, last, all)) if *id == track => {
                            *last = at;
                            all.extend(pcm);
                        }
                        slot => *slot = Some((track, at, pcm)),
                    }
                }
                Event::Ended { speaker, track } => {
                    let i = index(speaker);
                    if self.lanes[i].track.as_ref().is_some_and(|t| t.id == track) {
                        self.store(i, heard[i].take());
                        self.lanes[i].lost("wurde getrennt.");
                    }
                }
                Event::Plan(plan) => {
                    for (i, block) in heard.iter_mut().enumerate() {
                        let block = block.take();
                        self.store(i, block);
                    }
                    self.apply(plan);
                }
                Event::Command(command, reply) => {
                    let result = match command {
                        SessionCommand::Mark(text) => self.session.mark(self.origin.elapsed().as_secs_f64(), text),
                        SessionCommand::Note(id, text, anchor) => self.session.write_note(id.as_deref(), &text, anchor).map(|_| ()),
                    };
                    let _ = reply.send(result.map_err(|e| e.to_string()));
                }
            }
        }
        for (i, block) in heard.into_iter().enumerate() {
            self.store(i, block);
        }
    }

    fn store(&mut self, i: usize, block: Option<(u64, Instant, Vec<i16>)>) {
        let (Some((_, at, pcm)), Some(track)) = (block, self.lanes[i].track.as_mut()) else { return };
        let speaker = self.lanes[i].speaker;
        let arrived = (at.saturating_duration_since(self.origin).as_secs_f64() * SAMPLE_RATE as f64) as u64;
        let start = place(self.session.samples(speaker), arrived, pcm.len() as u64, !track.heard);
        (track.alive, track.heard) = (at, true);
        self.received[i] += pcm.len() as u64;
        self.lanes[i].notice = None;
        if let Err(e) = self.session.push_at(speaker, start, &pcm) {
            self.lanes[i].lost(&format!("lässt sich nicht speichern ({e})."));
        }
    }

    fn turn(&mut self) {
        for lane in &mut self.lanes {
            if lane.track.as_ref().is_some_and(|t| t.alive.elapsed() > STALLED) {
                lane.lost("liefert nichts.");
            }
        }
        self.session.tick();
        self.missing.store(self.lanes.iter().any(|l| l.track.is_none()), Ordering::Release);
        let [mic, sys] = &self.lanes;
        let call = sys.notice.as_ref().map(|n| if mic.track.is_some() { format!("{n} Das Mikrofon läuft weiter.") } else { n.clone() });
        *lock(&self.status) = CaptureStatus {
            mic_level: mic.level(self.session.mic_level),
            sys_level: sys.level(self.session.sys_level),
            // Das Mikrofon zuerst: ein fehlendes Ausgabegerät verdeckt es nie
            warning: [mic.notice.clone(), call].into_iter().flatten().reduce(|a, b| format!("{a} {b}")),
            received: self.received,
            recording: [mic.track.is_some(), sys.track.is_some()],
        };
    }
}

fn index(speaker: Speaker) -> usize {
    match speaker {
        Speaker::Du => 0,
        Speaker::Gegenüber => 1,
    }
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Fragt alle 2 s nach Geräten, abseits des Aufnahme-Threads: Ein hängendes `pactl` darf weder Ton noch Stille-Warnung aufhalten.
fn watch_devices(audio: Audio, home: PathBuf, mut seen: String, missing: Arc<AtomicBool>, inbox: mpsc::Sender<Event>, quit: mpsc::Receiver<()>) {
    while quit.recv_timeout(DEVICE_CHECK) == Err(mpsc::RecvTimeoutError::Timeout) {
        let config = load_config(&home);
        let now = fingerprint(&audio.runner, &config);
        if now != seen || missing.load(Ordering::Acquire) {
            let next = plan(&audio.runner, &config);
            // Scheiterte eine Abfrage vorübergehend (`!certain`), bleibt `seen` alt, damit der nächste Takt erneut wählt
            let uncertain = matches!(&next.mic, Err(u) if !u.certain) || matches!(&next.system, Err(u) if !u.certain);
            if inbox.send(Event::Plan(next)).is_err() {
                return;
            }
            if !uncertain {
                seen = now;
            }
        }
    }
}

/// Laufende Aufnahme. Sie beginnt nur mit einer [`MeetingSession`], und die gibt es nur mit Einverständnis.
pub struct LinuxCapture {
    stop: Arc<AtomicBool>,
    /// Abbruch-Schalter der Sitzung: Live-Erkennung und Abschluss warten nicht mehr
    cancel: Arc<AtomicBool>,
    inbox: mpsc::Sender<Event>,
    status: Arc<Mutex<CaptureStatus>>,
    thread: Option<JoinHandle<MeetingSession>>,
}

impl LinuxCapture {
    pub fn start(session: MeetingSession, audio: Audio) -> Result<Self, String> {
        let (inbox, events) = mpsc::channel();
        let (ready, opened) = mpsc::sync_channel(1);
        let (stop, cancel, status) = (Arc::new(AtomicBool::new(false)), session.cancel_handle(), Arc::default());
        let mut recorder = Recorder {
            audio,
            session,
            origin: Instant::now(),
            lanes: [Lane::new(Speaker::Du), Lane::new(Speaker::Gegenüber)],
            received: [0; 2],
            tracks_opened: 0,
            inbox: inbox.clone(),
            missing: Arc::default(),
            status: Arc::clone(&status),
        };
        let stopped = stop.clone();
        let run = move || {
            let home = recorder.session.home().to_path_buf();
            let config = load_config(&home);
            let seen = fingerprint(&recorder.audio.runner, &config);
            let first = plan(&recorder.audio.runner, &config);
            recorder.apply(first);
            recorder.turn();
            let (quit, quitting) = mpsc::channel();
            let (audio, missing, plans) = (recorder.audio.clone(), recorder.missing.clone(), recorder.inbox.clone());
            let watcher = thread::Builder::new()
                .name("tell-meeting-devices".into())
                .spawn(move || watch_devices(audio, home, seen, missing, plans, quitting));
            let _ = ready.send(());
            while !stopped.load(Ordering::Acquire) {
                if let Ok(event) = events.recv_timeout(TICK) {
                    recorder.handle(std::iter::once(event).chain(events.try_iter()));
                }
                recorder.turn();
            }
            // Mikrofon zuerst zu, dann den Rest einsortieren, der schon gelesen war
            let rest = recorder.close(&events);
            drop(quit);
            if let Ok(watcher) = watcher {
                let _ = watcher.join();
            }
            recorder.handle(rest.into_iter());
            recorder.session
        };
        let thread = thread::Builder::new().name("tell-meeting-capture".into()).spawn(run).map_err(|e| e.to_string())?;
        opened.recv().map_err(|_| "Die Aufnahme ist beim Start abgestürzt.".to_string())?;
        Ok(Self { stop, cancel, inbox, status, thread: Some(thread) })
    }

    pub fn mark(&self, text: String) -> Result<(), String> {
        self.command(SessionCommand::Mark(text))
    }
    /// Notizzeile im laufenden Meeting (`anchor_sec` = Meeting-Sekunde des ersten Zeichens)
    pub fn write_note(&self, note_id: Option<String>, text: String, anchor_sec: f64) -> Result<(), String> {
        self.command(SessionCommand::Note(note_id, text, anchor_sec))
    }
    fn command(&self, command: SessionCommand) -> Result<(), String> {
        let over = || "Aufnahme läuft nicht mehr".to_string();
        let (reply, result) = mpsc::sync_channel(1);
        self.inbox.send(Event::Command(command, reply)).map_err(|_| over())?;
        result.recv().map_err(|_| over())?
    }
    pub fn status(&self) -> CaptureStatus {
        lock(&self.status).clone()
    }
    /// Geteilter Zustand, auch nach dem Ende lesbar
    pub fn status_handle(&self) -> Arc<Mutex<CaptureStatus>> {
        self.status.clone()
    }

    /// Aufnahme beenden und Meeting abschließen. Beide Programme sind weg, bevor `engine` gefragt wird: Lädt das Modell noch,
    /// ist das Mikrofon schon zu.
    pub fn stop(mut self, engine: impl FnOnce() -> Option<SharedEngine>) -> Result<(Meeting, Option<String>), String> {
        let warning = self.status().warning;
        let session = self.end().ok_or("Die Aufnahme ist abgestürzt. Gesicherter Ton bleibt erhalten.")?;
        let meeting = session.finish_with_warning(engine().as_ref(), warning.clone()).map_err(|e| e.to_string())?;
        Ok((meeting, warning))
    }

    fn end(&mut self) -> Option<MeetingSession> {
        self.stop.store(true, Ordering::Release);
        self.thread.take()?.join().ok()
    }
}

impl Recorder {
    /// Beendet beide Programme und gibt zurück, was sie noch geliefert hatten
    fn close(&mut self, events: &mpsc::Receiver<Event>) -> Vec<Event> {
        for track in self.lanes.iter_mut().filter_map(|l| l.track.as_mut()) {
            track.end();
        }
        // Kein `Plan` mehr: der öffnete das Mikrofon wieder. Kein `Ended`: das war Absicht, kein Ausfall.
        events.try_iter().filter(|e| matches!(e, Event::Pcm { .. } | Event::Command(..))).collect()
    }
}

/// Ohne `stop` (Fehler, Panik, Ende des Servers): Programme beenden und schnell abschließen, ohne auf die Erkennung zu warten.
/// Audio bleibt erhalten, „Nur Text“ verwirft den Rest wie gewählt.
impl Drop for LinuxCapture {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
        if let Some(session) = self.end() {
            let _ = session.abort(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_line_up_with_arrival_and_only_real_gaps_are_filled() {
        // Erster Block kommt 300 ms nach dem Start an und ist 100 ms lang: er beginnt bei 200 ms
        assert_eq!(place(0, 4800, 1600, true), 3200);
        // Danach zählen die Proben, Schwankungen verschieben nichts
        assert_eq!(place(4800, 4800 + 1600 + JITTER, 1600, false), 4800);
        // Zu früh (Uhren laufen verschieden): nie überlappen, nie kürzen
        assert_eq!(place(9000, 4800, 1600, false), 9000);
        // Echte Lücke
        assert_eq!(place(4800, 32_000, 1600, false), 30_400);
        // Neu geöffnetes Gerät schließt auch eine kleine Lücke
        assert_eq!(place(4800, 8000, 1600, true), 6400);
    }
}
