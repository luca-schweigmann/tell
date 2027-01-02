//! Linux-Desktop: Mikrofonaufnahme über PipeWire (`pw-record`) oder ALSA (`arecord`) und Einfügen unter Wayland.
//!
//! Einfügen endet immer mit erreichbarem Text: Taste im Terminal `Strg+Umschalt+V`, sonst `Strg+V`; scheitert die Taste,
//! liegt der Text in der Zwischenablage und der Fehler sagt, wie es weitergeht. Ein kopiertes Bild oder Dateien verdrängt er nie.

use super::injector::{backup, Backup, InjectError, KeyBackend, PasteChord, RestoreCoordinator, TextInjector, WtypeInjector, PASTE_RESTORE_DELAY};
use super::runner::{CmdOutput, CommandRunner, RunOptions};
use crate::preroll::{samples_for, Ring};
use std::io::{self, Read};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

// Nur eigene Bindungen entfernen. Unbind("Escape") würde auch fremde Kürzel löschen.
const UNBIND_ESCAPE: &str = r#"
if tell_esc then
    for _, bind in ipairs(tell_esc) do bind:unbind() end
    tell_esc = nil
end
"#;

fn hypr_eval(runner: &dyn CommandRunner, lua: &str) -> bool {
    let opts = RunOptions { timeout: Duration::from_millis(500), ..Default::default() };
    runner.run("hyprctl", &["eval", lua], &opts).is_ok_and(|r| r.success() && r.stdout_str().trim() == "ok")
}

/// Diese Binärdatei als Shell-Befehl, auch im AppImage. Nach einem Update kann ihre Datei weg sein; dann gilt `tell` im PATH.
fn tell_command(exe: Option<PathBuf>) -> String {
    exe.filter(|p| p.is_file())
        .and_then(|p| p.to_str().map(|p| format!("'{}'", p.replace('\'', r"'\''"))))
        .unwrap_or_else(|| "tell".into())
}

fn lua_string(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', r"\\").replace('"', "\\\"").replace('\n', r"\n").replace('\r', r"\r"))
}

pub(crate) enum EscapeBinding {
    Hyprland(Arc<dyn CommandRunner>),
    #[cfg(target_os = "linux")]
    X11(super::x11::EscapeGrab),
}

impl EscapeBinding {
    // Auch nach einem harten Dienst-Neustart darf Esc nicht an Tell gebunden bleiben.
    pub fn clear_hyprland(runner: &dyn CommandRunner) {
        if !hypr_eval(runner, UNBIND_ESCAPE) {
            eprintln!("tell: Esc-Bindung unter Hyprland konnte nicht gelöst werden");
        }
    }

    pub fn bind(
        backend: &super::HotkeyBackend,
        runner: &Arc<dyn CommandRunner>,
        seq: u64,
        _on_edge: impl Fn(crate::escape::Escape) + Send + 'static,
    ) -> Option<Self> {
        match backend {
            super::HotkeyBackend::Hyprland => {
                let cmd = lua_string(&format!("{} trigger escape {seq} ", tell_command(std::env::current_exe().ok())));
                let script = format!(r#"{UNBIND_ESCAPE}
local cmd = {cmd}
tell_esc = {{}}
tell_esc[1] = hl.bind("Escape", hl.dsp.exec_cmd(cmd .. "press"), {{ ignore_mods = true }})
tell_esc[2] = hl.bind("Escape", hl.dsp.exec_cmd(cmd .. "release"), {{ ignore_mods = true, release = true }})
"#);
                let binding = Self::Hyprland(runner.clone());
                if hypr_eval(&**runner, &script) {
                    return Some(binding);
                }
                eprintln!("tell: Esc unter Hyprland nicht verfügbar");
                None
            }
            #[cfg(target_os = "linux")]
            super::HotkeyBackend::X11 => match super::x11::EscapeGrab::bind(_on_edge) {
                Ok(grab) => Some(Self::X11(grab)),
                Err(e) => {
                    eprintln!("tell: Esc unter X11 nicht verfügbar: {e}");
                    None
                }
            },
            _ => None,
        }
    }
}

impl Drop for EscapeBinding {
    fn drop(&mut self) {
        match self {
            Self::Hyprland(runner) => Self::clear_hyprland(&**runner),
            #[cfg(target_os = "linux")]
            Self::X11(grab) => grab.stop(),
        }
    }
}

// MARK: Aufnahme

pub type OnBlock = Box<dyn FnMut(&[i16]) + Send>;

pub use super::mic::{capture_command, CaptureCommand};

/// Laufende Aufnahme. Jeder Block (höchstens 20 ms) geht sofort an `on_block`.
pub struct Capture {
    child: Child,
    reader: JoinHandle<()>,
    /// Liest `stderr` des Aufnahmeprogramms laufend leer (sonst füllt ausführliche PipeWire-/ALSA-Diagnose die Pipe, und die
    /// Aufnahme blockiert mitten im Diktat) und behält nur die letzten `STDERR_KEEP` Bytes
    stderr_tail: Arc<Mutex<Vec<u8>>>,
    stderr_reader: JoinHandle<()>,
    /// So viele Samples wurden vom Leser schon an `on_block` übergeben (exakte Positionsgrenze beim Stopp)
    samples: Arc<AtomicU64>,
    /// Gesetzt, sobald `stop` das Programm selbst beendet: ein danach folgendes EOF ist kein unerwarteter Ausfall
    stopping: Arc<std::sync::atomic::AtomicBool>,
}

/// So viel von der Fehlerausgabe des Aufnahmeprogramms bleibt für die Fehlermeldung erhalten
const STDERR_KEEP: usize = 4096;

/// Liest `source` bis zum Ende und hält nur die letzten `STDERR_KEEP` Bytes im Puffer (Ringpuffer mit fester Obergrenze)
fn drain_tail(mut source: impl Read, tail: &Mutex<Vec<u8>>) {
    let mut chunk = [0u8; 1024];
    loop {
        let n = match source.read(&mut chunk) {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        let mut t = tail.lock().unwrap_or_else(|p| p.into_inner());
        t.extend_from_slice(&chunk[..n]);
        if t.len() > STDERR_KEEP {
            let excess = t.len() - STDERR_KEEP;
            t.drain(..excess);
        }
    }
}

impl Capture {
    /// Läuft das Aufnahmeprogramm noch?
    pub fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    /// Bisher gelesene Samples (für die exakte Stopp-Grenze der warmen Aufnahme)
    fn samples(&self) -> u64 {
        self.samples.load(Ordering::SeqCst)
    }

    pub fn start(cmd: &CaptureCommand, mut on_block: OnBlock) -> io::Result<Self> {
        let mut child = Command::new(cmd.program).args(&cmd.args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
        let mut stdout = child.stdout.take().expect("stdout ist eine Pipe");
        let stderr = child.stderr.take().expect("stderr ist eine Pipe");
        let stderr_tail = Arc::new(Mutex::new(Vec::new()));
        let sink = stderr_tail.clone();
        let stderr_reader = std::thread::spawn(move || drain_tail(stderr, &sink));
        let samples = Arc::new(AtomicU64::new(0));
        let counter = samples.clone();
        let stopping = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stopped = stopping.clone();
        let reader = std::thread::spawn(move || {
            // 20 ms bei 16 kHz/mono/s16 – kurze Blöcke statt 100-ms-Lesevorgängen: der Stopp wartet nicht auf einen
            // halbvollen Riesenblock, und das letzte Wort bleibt sauber an der Stopp-Grenze.
            let mut buf = [0u8; 640];
            let mut carry: Option<u8> = None;
            let mut pcm: Vec<i16> = Vec::with_capacity(320);
            loop {
                let n = match stdout.read(&mut buf) {
                    Ok(0) | Err(_) => {
                        // Unerwartetes Ende sofort melden (leerer Block = Aufnahme weg); beim eigenen Stopp ist es normal.
                        if !stopped.load(Ordering::SeqCst) {
                            on_block(&[]);
                        }
                        return;
                    }
                    Ok(n) => n,
                };
                pcm.clear();
                let data = &buf[..n];
                let mut i = 0;
                if let Some(lo) = carry.take() {
                    if !data.is_empty() {
                        pcm.push(i16::from_le_bytes([lo, data[0]]));
                        i = 1;
                    }
                }
                while i + 1 < data.len() {
                    pcm.push(i16::from_le_bytes([data[i], data[i + 1]]));
                    i += 2;
                }
                if i < data.len() {
                    carry = Some(data[i]);
                }
                if !pcm.is_empty() {
                    counter.fetch_add(pcm.len() as u64, Ordering::SeqCst);
                    on_block(&pcm);
                }
            }
        });
        Ok(Self { child, reader, stderr_tail, stderr_reader, samples, stopping })
    }

    /// Beenden, ohne das letzte Wort abzuschneiden. `Err`, wenn das Aufnahmeprogramm schon vorher ausgefallen war.
    pub fn stop(mut self) -> Result<(), String> {
        // Kein fester Warte-Block mehr: was das Programm beim SIGTERM noch in die Pipe schreibt, liest der Leser bis EOF.
        let mut died = matches!(self.child.try_wait(), Ok(Some(_)));
        if !died {
            // SIGTERM statt kill(): das Programm leert seinen Puffer noch in die Pipe
            self.stopping.store(true, Ordering::SeqCst);
            let sent = unsafe { libc::kill(self.child.id() as libc::pid_t, libc::SIGTERM) };
            if sent != 0 {
                died = true; // schon vor dem Signal von selbst beendet
            }
            let deadline = std::time::Instant::now() + Duration::from_secs(1);
            while self.child.try_wait().ok().flatten().is_none() {
                if std::time::Instant::now() > deadline {
                    let _ = self.child.kill();
                    let _ = self.child.wait();
                    break;
                }
                std::thread::sleep(Duration::from_millis(2));
            }
        }
        let _ = self.reader.join();
        if !died {
            return Ok(());
        }
        // das Programm ist beendet, der Leser liest den Rest gleich zu Ende (kurz warten, nie hängen)
        let deadline = Instant::now() + Duration::from_millis(200);
        while !self.stderr_reader.is_finished() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        let tail = self.stderr_tail.lock().unwrap_or_else(|p| p.into_inner());
        let text = String::from_utf8_lossy(&tail);
        let text = text.trim();
        // die letzten 500 Zeichen: dort steht der Grund für das Ende
        let skip = text.chars().count().saturating_sub(500);
        Err(text.chars().skip(skip).collect::<String>().trim().to_string())
    }
}

// MARK: Mikrofon des Dienstes

const RATE: u32 = 16_000;

/// Ergebnis der Mikrofon-Prüfung (`pactl`, `pw-record --help`): Aufnahmebefehl und ob das Gerät Bluetooth ist
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MicChoice {
    pub cmd: CaptureCommand,
    pub bluetooth: bool,
}

/// Was die Wahl bestimmt (`key` aus `mic` und `avoid-bluetooth-mic`: ändert er sich, wird neu geprüft) und der Vorpuffer
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MicSettings {
    pub key: String,
    pub pre_roll_ms: i64,
}

pub type StopMic = Box<dyn FnOnce() -> Result<(), String> + Send>;
type ProbeFn = Box<dyn Fn(&MicSettings) -> Result<MicChoice, String> + Send + Sync>;

/// Mikrofon des Dienstes. Gerät und Aufnahmeprogramm werden einmal geprüft (beim Start im Hintergrund) statt bei jedem
/// Tastendruck, und neu, wenn sich die Einstellung ändert, die Aufnahme scheitert oder ausgefallen ist oder sich die Geräte
/// ändern (`fingerprint`: Standardquelle und Quellen von PipeWire/PulseAudio, z. B. Wechsel zwischen zwei angeschlossenen
/// Mikrofonen). Mit Vorpuffer bleibt die Aufnahme nach einem Diktat `warm_for` lang offen: der nächste Tastendruck beginnt ohne
/// Kaltstart mit den letzten `pre-roll` ms. Das Schließen nach der Leerlaufzeit übernimmt ein einziger Timer-Thread je Mikrofon.
pub struct WarmMic {
    shared: Arc<Shared>,
    probe: ProbeFn,
    settings: Box<dyn Fn() -> MicSettings + Send + Sync>,
    fingerprint: Option<Box<dyn Fn() -> Option<String> + Send + Sync>>,
    warm_for: Duration,
}

struct Shared {
    state: Mutex<WarmState>,
    /// weckt den Timer-Thread (neue Frist, Ende)
    wake: Condvar,
    /// schließt eine warme Aufnahme auch im Leerlauf, sobald der Bildschirm gesperrt wird
    screen_locked: std::sync::OnceLock<Box<dyn Fn() -> bool + Send + Sync>>,
}

#[derive(Default)]
struct WarmState {
    choice: Option<(String, MicChoice)>,
    /// Geräteliste bei der letzten Prüfung
    fingerprint: Option<String>,
    running: Option<Running>,
    /// zählt jede Aufnahme; der Leerlauf-Timer schließt nur, wenn seitdem keine neue begann
    generation: u64,
    /// warme Aufnahme schließen um (Zeitpunkt, Aufnahme)
    close_at: Option<(Instant, u64)>,
    shutdown: bool,
    probes: u32,
}

struct Running {
    capture: Capture,
    cmd: CaptureCommand,
    route: Arc<RouteShared>,
}

/// Wohin die Blöcke gehen: während eines Diktats an die Aufnahme, sonst in den Vorpuffer. Jeder Block trägt seine
/// absolute Sample-Position; eine Stopp-Grenze (`cutoff`) teilt einen Block exakt an der Grenze, sodass weder das Ende
/// des alten Diktats in den nächsten Vorpuffer blutet noch ein Sample doppelt oder verloren geht.
struct Route {
    ring: Ring,
    live: Option<OnBlock>,
    position: u64,
    cutoff: Option<u64>,
}

struct RouteShared {
    state: Mutex<Route>,
    wake: Condvar,
}

impl RouteShared {
    fn new(capacity: usize) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(Route { ring: Ring::new(capacity), live: None, position: 0, cutoff: None }),
            wake: Condvar::new(),
        })
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Route> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Einen gelesenen Block an der aktuellen Sample-Position einsortieren. Nach einer Stopp-Grenze geht der Rest an
    /// den Ring (Vorpuffer des nächsten Diktats), nicht mehr an die alte Aufnahme.
    fn dispatch(&self, pcm: &[i16]) {
        let mut r = self.lock();
        let start = r.position;
        let end = start + pcm.len() as u64;
        r.position = end;
        match r.cutoff {
            Some(target) if end > target => {
                let split = target.saturating_sub(start).min(pcm.len() as u64) as usize;
                if split > 0 {
                    match r.live.as_mut() {
                        Some(live) => live(&pcm[..split]),
                        None => r.ring.push(&pcm[..split]),
                    }
                }
                if split < pcm.len() {
                    r.ring.push(&pcm[split..]);
                }
            }
            _ => match r.live.as_mut() {
                Some(live) => live(pcm),
                None => r.ring.push(pcm),
            },
        }
        if r.cutoff.is_some() {
            self.wake.notify_all();
        }
    }
}

impl WarmMic {
    pub fn new(
        probe: impl Fn(&MicSettings) -> Result<MicChoice, String> + Send + Sync + 'static,
        settings: impl Fn() -> MicSettings + Send + Sync + 'static,
        warm_for: Duration,
    ) -> Self {
        let shared = Arc::new(Shared { state: Mutex::default(), wake: Condvar::new(), screen_locked: std::sync::OnceLock::new() });
        let timer = shared.clone();
        std::thread::Builder::new().name("tell-mic-timer".into()).spawn(move || Self::timer(&timer)).expect("Timer-Thread des Mikrofons");
        Self { shared, probe: Box::new(probe), settings: Box::new(settings), fingerprint: None, warm_for }
    }

    /// Geräte-Fingerabdruck (`None`: unbekannt, dann zählt er nicht). Ändert er sich, wird vor der nächsten Aufnahme neu geprüft.
    pub fn with_fingerprint(mut self, f: impl Fn() -> Option<String> + Send + Sync + 'static) -> Self {
        self.fingerprint = Some(Box::new(f));
        self
    }

    /// Sperrabfrage für den Leerlauf-Vorpuffer: sperrt der Bildschirm, bleibt das physische Mikrofon nicht warm offen.
    pub fn with_screen_locked(self, f: impl Fn() -> bool + Send + Sync + 'static) -> Self {
        let _ = self.shared.screen_locked.set(Box::new(f));
        self
    }

    /// Schließt ein warm gehaltenes Mikrofon sofort (z. B. bei Bildschirmsperre), ohne eine aktive Aufnahme zu unterbrechen.
    pub fn close_warm(&self) {
        let mut st = self.lock();
        if st.close_at.is_none() {
            return;
        }
        st.close_at = None;
        let Some(r) = st.running.take() else { return };
        drop(st);
        let _ = r.capture.stop();
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, WarmState> {
        self.shared.state.lock().unwrap()
    }

    /// Gerät schon vor dem ersten Tastendruck prüfen
    pub fn prime(&self) {
        let settings = (self.settings)();
        let fp = self.fingerprint.as_ref().and_then(|f| f());
        let mut st = self.lock();
        if self.choice(&mut st, &settings, false).is_ok() {
            st.fingerprint = fp;
        }
    }

    /// Wie oft Gerät und Programm geprüft wurden
    pub fn probes(&self) -> u32 {
        self.lock().probes
    }

    /// Läuft die Aufnahme gerade (in einem Diktat oder warm)?
    pub fn is_open(&self) -> bool {
        self.lock().running.as_mut().is_some_and(|r| r.capture.alive())
    }

    fn choice(&self, st: &mut WarmState, settings: &MicSettings, force: bool) -> Result<MicChoice, String> {
        if let Some((key, c)) = st.choice.as_ref().filter(|_| !force) {
            if *key == settings.key {
                return Ok(c.clone());
            }
        }
        st.probes += 1;
        let c = (self.probe)(settings).inspect_err(|_| st.choice = None)?;
        st.choice = Some((settings.key.clone(), c.clone()));
        Ok(c)
    }

    fn spawn(cmd: &CaptureCommand, capacity: usize) -> io::Result<Running> {
        let route = RouteShared::new(capacity);
        let sink = route.clone();
        let capture = Capture::start(cmd, Box::new(move |pcm| sink.dispatch(pcm)))?;
        Ok(Running { capture, cmd: cmd.clone(), route })
    }

    /// Aufnahme beginnen. Gibt das Beenden zurück und wie viele Samples Vorpuffer als erster Block kamen.
    pub fn start(&self, mut on_block: OnBlock) -> Result<(StopMic, u64), String> {
        let settings = (self.settings)();
        let capacity = samples_for(settings.pre_roll_ms, RATE);
        // Die Sample-Grenze des Tastendrucks sofort festhalten, bevor pactl/probe laufen: Vorpuffer aus dem Ring nehmen und
        // alle danach eintreffenden Blöcke in einem kleinen Sammler halten, damit die Vorlauf-Länge exakt dem Druck entspricht.
        let collector: Arc<Mutex<Vec<i16>>> = Arc::new(Mutex::new(Vec::new()));
        let hooked_route = {
            let mut st = self.lock();
            // Der Leerlauf-Timer darf die warme Aufnahme während der Geräteprüfung nicht unter dem Tastendruck schließen.
            st.close_at = None;
            if let Some(r) = st.running.as_mut() {
                if r.capture.alive() {
                    let route = r.route.clone();
                    let mut rt = route.lock();
                    rt.ring.set_capacity(capacity);
                    let prefix = rt.ring.take();
                    let coll = collector.clone();
                    rt.cutoff = None;
                    rt.live = Some(Box::new(move |pcm| coll.lock().unwrap().extend_from_slice(pcm)));
                    drop(rt);
                    Some((route, prefix))
                } else {
                    None
                }
            } else {
                None
            }
        };
        let (hooked_route, mut prefix) = match hooked_route {
            Some((route, prefix)) => (Some(route), prefix),
            None => (None, Vec::new()),
        };
        // außerhalb des Locks: fragt PipeWire/PulseAudio (gleichzeitig, nicht nacheinander)
        let fp = self.fingerprint.as_ref().and_then(|f| f());
        let mut st = self.lock();
        st.close_at = None;
        // ausgefallene Aufnahme (Gerät abgezogen, Dienst neu gestartet) oder andere Geräte: die gemerkte Wahl gilt nicht mehr
        let dead = st.running.as_mut().is_some_and(|r| !r.capture.alive());
        let moved = fp.is_some() && fp != st.fingerprint;
        let mut choice = match self.choice(&mut st, &settings, dead || moved) {
            Ok(c) => c,
            Err(e) => {
                // Frist ist schon aufgehoben: ohne gültige Wahl die warme Aufnahme sofort schließen, nie ohne Ende weiterlaufen lassen
                if let Some(r) = st.running.take() {
                    let _ = r.capture.stop();
                }
                return Err(e);
            }
        };
        if fp.is_some() {
            st.fingerprint = fp;
        }
        let stale = st.running.as_mut().is_some_and(|r| !r.capture.alive() || r.cmd != choice.cmd);
        if stale {
            if let Some(r) = st.running.take() {
                let _ = r.capture.stop();
            }
        }
        if st.running.is_none() {
            let running = match Self::spawn(&choice.cmd, capacity) {
                Ok(r) => r,
                Err(_) => {
                    // Gerät oder Programm hat sich geändert: einmal neu prüfen
                    choice = self.choice(&mut st, &settings, true)?;
                    Self::spawn(&choice.cmd, capacity).map_err(|e| format!("{} startet nicht: {e}", choice.cmd.program))?
                }
            };
            st.running = Some(running);
        }
        let running = st.running.as_ref().expect("gerade gestartet");
        let same_route = hooked_route.as_ref().is_some_and(|h| Arc::ptr_eq(h, &running.route));
        if !same_route {
            prefix.clear();
            collector.lock().unwrap().clear();
        }
        let pre_roll = {
            let route = running.route.clone();
            let mut rt = route.lock();
            rt.ring.set_capacity(capacity);
            let collected = std::mem::take(&mut *collector.lock().unwrap());
            let pre = prefix.len() as u64;
            if !prefix.is_empty() {
                on_block(&prefix);
            }
            if !collected.is_empty() {
                on_block(&collected);
            }
            rt.cutoff = None;
            rt.live = Some(on_block);
            pre
        };
        st.generation += 1;
        let (shared, generation, warm_for) = (self.shared.clone(), st.generation, self.warm_for);
        let keep_warm = capacity > 0 && !choice.bluetooth;
        Ok((Box::new(move || Self::stop(&shared, generation, keep_warm, warm_for)), pre_roll))
    }

    fn stop(shared: &Arc<Shared>, generation: u64, keep_warm: bool, warm_for: Duration) -> Result<(), String> {
        let mut st = shared.state.lock().unwrap();
        if st.generation != generation {
            return Ok(());
        }
        let Some(r) = st.running.as_mut() else { return Ok(()) };
        if keep_warm && r.capture.alive() {
            // Exakte Stopp-Grenze: alle bis hier gelesenen Samples gehen noch an die laufende Aufnahme; alles danach in den
            // Ring für das nächste Diktat. Kein fester Sleep, der Stop kehrt nach dem Umschalten sofort zurück.
            let route = r.route.clone();
            let target = r.capture.samples();
            let mut route_state = route.lock();
            route_state.cutoff = Some(target);
            while route_state.position < target {
                route_state = route.wake.wait(route_state).unwrap_or_else(|p| p.into_inner());
            }
            route_state.live = None;
            route_state.cutoff = None;
            drop(route_state);
            if r.capture.alive() {
                st.close_at = Some((Instant::now() + warm_for, generation));
                shared.wake.notify_all();
                return Ok(());
            }
        }
        let r = st.running.take().expect("oben geprüft");
        let route = r.route.clone();
        let result = r.capture.stop(); // der Rest im Puffer geht noch an die Aufnahme
        route.lock().live = None;
        if result.is_err() {
            st.choice = None; // beim nächsten Mal neu prüfen
        }
        result
    }

    /// Einziger Timer je Mikrofon: schließt die warme Aufnahme, wenn ihre Frist ohne neues Diktat abläuft
    fn timer(shared: &Shared) {
        let mut st = shared.state.lock().unwrap();
        loop {
            if st.shutdown {
                return;
            }
            match st.close_at {
                None => st = shared.wake.wait(st).unwrap(),
                Some((at, generation)) => {
                    let locked = shared.screen_locked.get().is_some_and(|f| f());
                    let now = Instant::now();
                    if !locked && now < at {
                        let wait = if shared.screen_locked.get().is_some() { (at - now).min(Duration::from_secs(1)) } else { at - now };
                        st = shared.wake.wait_timeout(st, wait).unwrap().0;
                        continue;
                    }
                    st.close_at = None;
                    if st.generation != generation {
                        continue;
                    }
                    let Some(r) = st.running.take() else { continue };
                    drop(st);
                    let _ = r.capture.stop(); // ohne Lock: das Beenden wartet auf das Programm
                    st = shared.state.lock().unwrap();
                }
            }
        }
    }
}

impl Drop for WarmMic {
    fn drop(&mut self) {
        let mut st = self.lock();
        st.shutdown = true;
        if let Some(r) = st.running.take() {
            drop(st);
            let _ = r.capture.stop();
        }
        self.shared.wake.notify_all();
    }
}

/// Fingerabdruck der Mikrofone für `WarmMic::with_fingerprint`: Standardquelle und Namen aller Quellen (ohne ihren
/// Laufzustand, der sich durch die eigene Aufnahme ändert). `None` ohne `pactl`.
pub fn source_fingerprint(runner: &dyn CommandRunner) -> Option<String> {
    if !runner.exists("pactl") {
        return None;
    }
    // Beide Abfragen zugleich: die Latenz des Tastendrucks wartet höchstens auf einen pactl-Aufruf, nicht auf zwei.
    let (default, list) = std::thread::scope(|s| {
        let d = s.spawn(|| runner.run("pactl", &["get-default-source"], &RunOptions::default()));
        let l = s.spawn(|| runner.run("pactl", &["list", "short", "sources"], &RunOptions::default()));
        (d.join().ok().and_then(|r| r.ok()), l.join().ok().and_then(|r| r.ok()))
    });
    let default = default.filter(CmdOutput::success)?.stdout_str();
    let list = list.filter(CmdOutput::success)?.stdout_str();
    let mut names: Vec<&str> = list.lines().filter_map(|l| l.split('\t').nth(1)).collect();
    names.sort_unstable();
    Some(format!("{}|{}", default.trim(), names.join(",")))
}

// MARK: Einfügen

/// Fensterklassen, in denen `Strg+V` nicht einfügt
const TERMINALS: [&str; 12] = [
    "alacritty", "foot", "footclient", "kitty", "com.mitchellh.ghostty", "org.wezfurlong.wezterm", "org.kde.konsole",
    "org.gnome.terminal", "gnome-terminal-server", "org.gnome.ptyxis", "xfce4-terminal", "terminator",
];

pub fn is_terminal(class: &str) -> bool {
    TERMINALS.contains(&class.to_lowercase().as_str())
}

/// So lange darf eine Abfrage beim Tastendruck dauern; danach gilt die Antwort als unbekannt
const PROBE: Duration = Duration::from_millis(500);

fn probe(runner: &dyn CommandRunner, program: &str, args: &[&str]) -> Option<CmdOutput> {
    runner.run(program, args, &RunOptions { timeout: PROBE, ..Default::default() }).ok().filter(CmdOutput::success)
}

/// Programm im Vordergrund, wie der Desktop es nennt (Fensterklasse oder App-ID). `None`: nicht feststellbar, etwa unter
/// GNOME und KDE mit Wayland, die es keinem Programm sagen.
pub fn active_app(backend: &super::HotkeyBackend, runner: &dyn CommandRunner) -> Option<String> {
    let app = match backend {
        super::HotkeyBackend::Hyprland => parse_active_window(&probe(runner, "hyprctl", &["activewindow", "-j"])?.stdout)?.class,
        #[cfg(target_os = "linux")]
        super::HotkeyBackend::X11 => super::x11::active_app()?,
        _ if runner.exists("swaymsg") => focused_sway_app(&serde_json::from_slice(&probe(runner, "swaymsg", &["-t", "get_tree", "-r"])?.stdout).ok()?)?,
        _ => return None,
    };
    Some(app.trim().to_string()).filter(|a| !a.is_empty())
}

fn focused_sway_app(node: &serde_json::Value) -> Option<String> {
    if node["focused"] == true {
        return node["app_id"].as_str().or_else(|| node["window_properties"]["class"].as_str()).map(str::to_string);
    }
    ["nodes", "floating_nodes"].iter().filter_map(|k| node[k].as_array()).flatten().find_map(focused_sway_app)
}

/// Ist der Bildschirm gesperrt? Unbekannt zählt als nein, die Zeitgrenze der Aufnahme gilt trotzdem.
pub fn screen_locked(backend: &super::HotkeyBackend, runner: &dyn CommandRunner) -> bool {
    if *backend == super::HotkeyBackend::Hyprland {
        if let Some(out) = probe(runner, "hyprctl", &["locked", "-j"]) {
            if let Some(locked) = serde_json::from_slice::<serde_json::Value>(&out.stdout).ok().and_then(|v| v["locked"].as_bool()) {
                return locked;
            }
        }
    }
    probe(runner, "loginctl", &["show-session", "auto", "--property=LockedHint", "--value"]).is_some_and(|o| o.stdout_str().trim() == "yes")
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ActiveWindow {
    class: String,
    /// stabile Kennung (Hyprland-Adresse, sonst Klassen-Fallback)
    id: String,
}

fn parse_active_window(stdout: &[u8]) -> Option<ActiveWindow> {
    let window: serde_json::Value = serde_json::from_slice(stdout).ok()?;
    let class = window["class"].as_str().unwrap_or_default().trim().to_string();
    let id = window["address"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| (!class.is_empty()).then(|| format!("class:{}", class.to_lowercase())))?;
    Some(ActiveWindow { class, id })
}

/// Aktives Hyprland-Fenster, sofern `hyprctl` es meldet (für Fokusprüfung und Terminal-Erkennung)
fn hyprland_active_window(runner: &dyn CommandRunner) -> Option<ActiveWindow> {
    let out = runner.run("hyprctl", &["activewindow", "-j"], &RunOptions::default()).ok()?;
    if !out.success() {
        return None;
    }
    parse_active_window(&out.stdout)
}

pub struct WaylandInjector {
    runner: Arc<dyn CommandRunner>,
    hyprland: bool,
    /// Einfügen-Taste außerhalb von Terminals
    pub paste_chord: PasteChord,
    pub restore_clipboard: bool,
    /// Wartezeit nach der Einfügen-Taste, bevor die alte Zwischenablage zurückkommt (`paste-restore-delay`)
    pub restore_delay: Duration,
    delays: bool,
    warning: Arc<Mutex<Option<String>>>,
    restore: Arc<RestoreCoordinator>,
}

impl WaylandInjector {
    pub fn new(runner: Arc<dyn CommandRunner>, hyprland: bool) -> Self {
        Self {
            runner,
            hyprland,
            paste_chord: PasteChord::CtrlV,
            restore_clipboard: true,
            restore_delay: PASTE_RESTORE_DELAY,
            delays: true,
            warning: Arc::new(Mutex::new(None)),
            restore: RestoreCoordinator::new(),
        }
    }

    /// Ohne Wartezeiten (Tests)
    pub fn without_delays(mut self) -> Self {
        self.delays = false;
        self
    }

    fn active_window(&self) -> Option<ActiveWindow> {
        self.hyprland.then(|| hyprland_active_window(&*self.runner)).flatten()
    }

    fn paste(
        &self,
        backend: KeyBackend,
        chord: PasteChord,
        text: &str,
        expected_focus: Option<String>,
    ) -> Result<(), InjectError> {
        let mut w = WtypeInjector::new(self.runner.clone())
            .with_backend(backend)
            .with_warning(self.warning.clone())
            .with_restore(self.restore.clone());
        w.after_paste = self.restore_delay;
        if !self.delays {
            w = w.without_delays();
        }
        w.paste_chord = chord;
        w.restore_clipboard = self.restore_clipboard;
        if self.hyprland && expected_focus.is_some() {
            let runner = self.runner.clone();
            w.set_focus_guard(Arc::new(move || hyprland_active_window(&*runner).map(|w| w.id)), expected_focus.clone());
        }
        w.insert_at(text, expected_focus.as_deref())
    }

    fn insert_inner(&self, text: &str, captured_focus: Option<String>) -> Result<(), InjectError> {
        *self.warning.lock().unwrap() = None;
        if !self.runner.exists("wl-copy") {
            return Err(InjectError::Unsupported("Zum Einfügen fehlt das Paket wl-clipboard. Dein Text ist gesichert und im Verlauf kopierbar.".into()));
        }
        let active = self.active_window();
        let chord = if active.as_ref().is_some_and(|w| is_terminal(&w.class)) {
            PasteChord::CtrlShiftV
        } else {
            self.paste_chord
        };
        let expected_focus = captured_focus.or_else(|| active.map(|w| w.id));
        if self.runner.exists("wtype") {
            match self.paste(KeyBackend::Wtype, chord, text, expected_focus.clone()) {
                Ok(()) => return Ok(()),
                // Nur sauberer Start-/Verfügbarkeitsfehler vor Wirkung: dann darf ydotool übernehmen. Ein Timeout,
                // Fokuswechsel oder Fehler nach begonnenem Tippen wird nicht blind wiederholt.
                Err(e) if e.safe_to_fallback() => {}
                Err(e) => return Err(e),
            }
        }
        if self.runner.exists("ydotool") {
            match self.paste(KeyBackend::Ydotool, chord, text, expected_focus) {
                Ok(()) => return Ok(()),
                Err(e) if e.safe_to_fallback() => {}
                Err(e) => return Err(e),
            }
        }
        let hint = if self.runner.exists("wtype") || self.runner.exists("ydotool") { "" } else { " Damit Tell selbst einfügt, installiere wtype oder ydotool." };
        // nur über leere oder reine Text-Zwischenablage legen: Bild, HTML oder Dateien verdrängt das Diktat nie
        if !matches!(backup(&*self.runner, false), Ok(Some(Backup::Empty | Backup::Text(_)))) {
            return Err(InjectError::Unsupported(format!("Einfügen ging nicht. Dein Diktat ist im Verlauf gesichert und dort kopierbar, deine Zwischenablage ist unverändert.{hint}")));
        }
        let copy = RunOptions { stdin: Some(text.as_bytes().to_vec()), capture: false, ..Default::default() };
        let copied = self.runner.run("wl-copy", &["--type", "text/plain;charset=utf-8"], &copy).is_ok_and(|o| o.success());
        if !copied {
            return Err(InjectError::Unsupported("Einfügen ging nicht. Dein Text ist gesichert und im Verlauf kopierbar.".into()));
        }
        let key = match chord {
            PasteChord::CtrlV => "Strg+V",
            PasteChord::CtrlShiftV => "Strg+Umschalt+V",
            PasteChord::ShiftInsert => "Umschalt+Einfg",
        };
        Err(InjectError::Unsupported(format!("Dein Text liegt in der Zwischenablage, füge ihn mit {key} ein.{hint}")))
    }
}

impl TextInjector for WaylandInjector {
    fn name(&self) -> &'static str {
        "wayland"
    }

    fn capture_focus(&self) -> Option<String> {
        self.active_window().map(|w| w.id)
    }

    fn take_warning(&self) -> Option<String> {
        self.warning.lock().unwrap().take()
    }

    fn insert(&self, text: &str) -> Result<(), InjectError> {
        self.insert_inner(text, None)
    }

    fn insert_at(&self, text: &str, expected_focus: Option<&str>) -> Result<(), InjectError> {
        self.insert_inner(text, expected_focus.map(str::to_string))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::injector::fake::{Clipboard, TEXT};
    use crate::platform::injector::TYPE_CHUNK_CHARS;
    use crate::platform::runner::ScriptedRunner;
    use std::sync::Mutex;

    #[test]
    fn hyprland_scopes_both_escape_edges_to_the_recording() {
        let runner = Arc::new(ScriptedRunner::new(&["hyprctl"], |_| Ok(CmdOutput::ok("ok"))));
        let commands: Arc<dyn CommandRunner> = runner.clone();
        let binding = EscapeBinding::bind(&crate::platform::HotkeyBackend::Hyprland, &commands, 42, |_| {}).unwrap();
        let bind = &runner.lines()[0];
        assert!(bind.contains("trigger escape 42 ") && bind.contains("press") && bind.contains("release = true"));
        assert!(!bind.contains("non_consuming") && !bind.contains("repeating"));
        drop(binding);
        let lines = runner.lines();
        assert_eq!(lines.len(), 2);
        assert!(lines[1].contains("bind:unbind()") && !lines[1].contains("hl.unbind"));
    }

    #[test]
    fn escape_runs_this_binary_even_from_odd_paths() {
        let runner = Arc::new(ScriptedRunner::new(&["hyprctl"], |_| Ok(CmdOutput::ok("ok"))));
        let commands: Arc<dyn CommandRunner> = runner.clone();
        drop(EscapeBinding::bind(&crate::platform::HotkeyBackend::Hyprland, &commands, 7, |_| {}));
        let exe = std::env::current_exe().unwrap();
        assert!(runner.lines()[0].contains(&format!("'{}' trigger escape 7 ", exe.display())), "{}", runner.lines()[0]);
        assert!(!runner.lines()[0].contains(".local/bin"));

        // Pfad mit Leerzeichen, Anführungszeichen, `$` und `\`: die Shell bekommt genau diese Datei
        let dir = tempfile::tempdir().unwrap();
        let odd = dir.path().join("a b'c\"$HOME\\d");
        std::fs::write(&odd, "").unwrap();
        let out = std::process::Command::new("sh").arg("-c").arg(format!("printf %s {}", tell_command(Some(odd.clone())))).output().unwrap();
        assert_eq!(String::from_utf8(out.stdout).unwrap(), odd.to_str().unwrap());
        assert_eq!(lua_string("a\\b\"c\nd"), r#""a\\b\"c\nd""#);
        assert_eq!(tell_command(Some(dir.path().join("tell (deleted)"))), "tell");
        assert_eq!(tell_command(None), "tell");
    }

    #[test]
    fn foreground_app_and_lock_state_per_desktop() {
        use crate::platform::HotkeyBackend::{Hyprland, WaylandPortal};
        let runner = |tools: &[&str], reply: &'static str| ScriptedRunner::new(tools, move |_| Ok(CmdOutput::ok(reply)));
        let hypr = |reply| active_app(&Hyprland, &runner(&["hyprctl"], reply));
        assert_eq!(hypr(r#"{"address":"0x1","class":"org.keepassxc.KeePassXC"}"#).as_deref(), Some("org.keepassxc.KeePassXC"));
        assert_eq!((hypr("{}"), hypr(r#"{"address":"0x1","class":" "}"#), hypr("kaputt")), (None, None, None));

        let tree = r#"{"focused":false,"nodes":[{"nodes":[{"app_id":"foot","focused":false}],"floating_nodes":[{"app_id":null,"window_properties":{"class":"Slack"},"focused":true}]}]}"#;
        assert_eq!(active_app(&WaylandPortal, &runner(&["swaymsg"], tree)).as_deref(), Some("Slack"));
        assert_eq!(active_app(&WaylandPortal, &runner(&["swaymsg"], r#"{"nodes":[{"focused":true}]}"#)), None);
        assert_eq!(active_app(&WaylandPortal, &runner(&[], tree)), None, "ohne sway sagt es niemand");

        assert!(screen_locked(&Hyprland, &runner(&["hyprctl"], r#"{"locked": true}"#)));
        assert!(!screen_locked(&Hyprland, &runner(&["hyprctl"], r#"{"locked": false}"#)));
        assert!(screen_locked(&WaylandPortal, &runner(&["loginctl"], "yes\n")));
        assert!(!screen_locked(&WaylandPortal, &runner(&["loginctl"], "no\n")));
        assert!(!screen_locked(&WaylandPortal, &runner(&["loginctl"], "")));
    }

    fn desktop(tools: &[&str], class: &'static str, broken: &'static [&'static str]) -> Arc<ScriptedRunner> {
        with_clipboard(&Clipboard::new(TEXT, "alt"), tools, class, broken)
    }

    /// Desktop mit Data-Control (sway, Hyprland, KDE): die Zwischenablage kommt bedingt über den Anbieter zurück
    fn with_clipboard(clip: &Clipboard, tools: &[&str], class: &'static str, broken: &'static [&'static str]) -> Arc<ScriptedRunner> {
        let clip_run = clip.clone();
        let clip_own = clip.clone();
        let clip_serve = clip.clone();
        Arc::new(
            ScriptedRunner::new(tools, move |c| {
                Ok(match c.program.as_str() {
                    "hyprctl" => CmdOutput::ok(&format!("{{\"class\": \"{class}\"}}")),
                    p if broken.contains(&p) => CmdOutput::fail(1, "geht nicht"),
                    _ => clip_run.answer(c),
                })
            })
            .with_owner(move |c| {
                if broken.contains(&"wl-copy") {
                    return Err(io::Error::other("geht nicht"));
                }
                Ok(Some(clip_own.claim(c.stdin.as_deref().unwrap_or_default())))
            })
            .with_formats(move |f, expect| Ok(clip_serve.serve(f, expect))),
        )
    }

    fn insert(r: &Arc<ScriptedRunner>) -> Result<(), InjectError> {
        WaylandInjector::new(r.clone(), true).without_delays().insert("Grüße")
    }

    #[test]
    fn terminal_gets_ctrl_shift_v_and_other_apps_ctrl_v() {
        let all = ["wl-copy", "wl-paste", "wtype"];
        let r = desktop(&all, "Alacritty", &[]);
        insert(&r).unwrap();
        assert!(r.lines().contains(&"wtype -M ctrl -M shift -k v -m shift -m ctrl".into()), "{:?}", r.lines());
        let clip = Clipboard::new(TEXT, "alt");
        let r = with_clipboard(&clip, &all, "firefox", &[]);
        insert(&r).unwrap();
        assert!(r.lines().contains(&"wtype -M ctrl -k v -m ctrl".into()), "{:?}", r.lines());
        assert_eq!(clip.get().1, "alt", "Zwischenablage kommt zurück");
    }

    #[test]
    fn ydotool_takes_over_when_the_compositor_rejects_wtype() {
        let r = desktop(&["wl-copy", "wl-paste", "wtype", "ydotool"], "kitty", &["wtype"]);
        insert(&r).unwrap();
        assert!(r.lines().contains(&"ydotool key 29:1 42:1 47:1 47:0 42:0 29:0".into()), "{:?}", r.lines());
    }

    #[test]
    fn text_stays_in_the_clipboard_when_no_key_can_be_pressed() {
        for (tools, broken) in [(vec!["wl-copy", "wl-paste"], &[][..]), (vec!["wl-copy", "wl-paste", "wtype", "ydotool"], &["wtype", "ydotool"][..])] {
            let clip = Clipboard::new(TEXT, "alt");
            let r = with_clipboard(&clip, &tools, "firefox", broken);
            let msg = insert(&r).unwrap_err().to_string();
            assert!(msg.contains("Zwischenablage") && msg.contains("Strg+V"), "{msg}");
            assert_eq!(msg.contains("installiere wtype"), broken.is_empty(), "{msg}");
            assert_eq!(clip.get().1, "Grüße");
        }
    }

    #[test]
    fn copied_images_and_files_survive_when_no_key_can_be_pressed() {
        for types in ["image/png\n", "text/uri-list\ntext/plain\n"] {
            for (tools, broken) in [(vec!["wl-copy", "wl-paste"], &[][..]), (vec!["wl-copy", "wl-paste", "wtype", "ydotool"], &["wtype", "ydotool"][..])] {
                let clip = Clipboard::new(types, "Inhalt");
                let msg = insert(&with_clipboard(&clip, &tools, "firefox", broken)).unwrap_err().to_string();
                assert!(msg.contains("im Verlauf gesichert"), "{msg}");
                assert_eq!(clip.get(), (types.into(), "Inhalt".into()));
            }
        }
    }

    #[test]
    fn missing_or_broken_clipboard_names_the_saved_text() {
        let msg = insert(&desktop(&[], "firefox", &[])).unwrap_err().to_string();
        assert!(msg.contains("wl-clipboard") && msg.contains("gesichert") && !msg.contains("tell recover"), "{msg}");
        let msg = insert(&desktop(&["wl-copy", "wl-paste"], "firefox", &["wl-copy"])).unwrap_err().to_string();
        assert!(msg.contains("gesichert") && msg.contains("Verlauf") && !msg.contains("tell recover"), "{msg}");
    }

    #[test]
    fn capture_prefers_pipewire_then_alsa_then_explains() {
        let pw = |help: &'static str| ScriptedRunner::new(&["pw-record", "arecord"], move |_| Ok(CmdOutput::ok(help)));
        let c = capture_command(&pw("-a, --raw  RAW mode"), Some("alsa_input.usb")).unwrap();
        assert_eq!(c.program, "pw-record");
        assert!(c.args.contains(&"--target=alsa_input.usb".to_string()));
        assert_eq!(capture_command(&pw("altes pw-record"), None).unwrap().program, "arecord");
        let msg = capture_command(&ScriptedRunner::ok(&[]), None).unwrap_err().to_string();
        assert!(msg.contains("pw-record") && msg.contains("alsa-utils"), "{msg}");
        // Ubuntu 24.04: pw-record ist da, kann aber kein --raw; die Meldung darf nicht „pw-record fehlt“ sagen
        let old = ScriptedRunner::new(&["pw-record"], |_| Ok(CmdOutput::ok("altes pw-record")));
        let msg = capture_command(&old, None).unwrap_err().to_string();
        assert!(msg.contains("zu alt") && msg.contains("alsa-utils") && !msg.contains("pipewire-bin"), "{msg}");
    }

    #[test]
    fn capture_delivers_every_sample_and_reports_a_dead_recorder() {
        let run = |script: &str| {
            let got = Arc::new(Mutex::new(Vec::new()));
            let sink = got.clone();
            let cmd = CaptureCommand { program: "sh", args: vec!["-c".into(), script.into()] };
            let c = Capture::start(&cmd, Box::new(move |b| sink.lock().unwrap().extend_from_slice(b))).unwrap();
            std::thread::sleep(Duration::from_millis(300));
            let r = c.stop();
            let n = got.lock().unwrap().len();
            (r, n)
        };
        // der Rest, den das Programm erst beim Beenden schreibt, gehört zur Aufnahme
        let (r, n) = run("trap 'head -c 1000 /dev/zero; exit 0' TERM; head -c 5000 /dev/zero; while :; do sleep 0.02; done");
        assert_eq!((r, n), (Ok(()), 3000));
        let (r, n) = run("head -c 4000 /dev/zero; echo 'Gerät weg' >&2");
        assert_eq!((r, n), (Err("Gerät weg".into()), 2000));
    }

    #[test]
    fn stop_boundary_splits_samples_exactly_between_recording_and_next_pre_roll() {
        let route = RouteShared::new(4);
        let live = Arc::new(Mutex::new(Vec::new()));
        let sink = live.clone();
        route.lock().live = Some(Box::new(move |pcm| sink.lock().unwrap().extend_from_slice(pcm)));
        route.dispatch(&[1, 2, 3]);
        route.lock().cutoff = Some(4);
        route.dispatch(&[4, 5, 6]); // Grenze mitten im Block: 4 gehört noch zur Aufnahme, 5/6 in den Ring
        route.dispatch(&[7, 8]);
        let mut r = route.lock();
        r.live = None;
        let pre_roll = r.ring.take();
        drop(r);
        assert_eq!(*live.lock().unwrap(), vec![1, 2, 3, 4], "Wortende bleibt bei der alten Aufnahme");
        assert_eq!(pre_roll, vec![5, 6, 7, 8], "Rest blutet nicht in den nächsten Vorpuffer");
    }

    #[test]
    fn warm_mic_stop_returns_faster_than_the_old_60ms_floor() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let mic = warm_mic(talking(), settings, false, Duration::from_secs(60));
        let (stop, _) = mic.start(sink().1).unwrap();
        std::thread::sleep(Duration::from_millis(120));
        let t = Instant::now();
        stop().unwrap();
        assert!(t.elapsed() < Duration::from_millis(50), "Stop-Floor entfernt: {:?}", t.elapsed());
        assert!(mic.is_open(), "bleibt für den Vorpuffer warm");
    }

    #[test]
    fn direct_follow_up_recording_gets_only_fresh_audio_in_its_pre_roll() {
        // Aufnahmequelle: schreibt Wert 257, bis die Markierungsdatei entsteht, danach 514 (wie zwei verschiedene Wörter).
        let dir = tempfile::tempdir().unwrap();
        let flag = dir.path().join("zweiter");
        let cmd = CaptureCommand {
            program: "sh",
            args: vec![
                "-c".into(),
                format!(
                    r#"a=$(head -c 320 /dev/zero | tr '\0' '\1'); b=$(head -c 320 /dev/zero | tr '\0' '\2'); while [ ! -f '{}' ]; do printf '%s' "$a"; sleep 0.01; done; while :; do printf '%s' "$b"; sleep 0.01; done"#,
                    flag.display()
                ),
            ],
        };
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let mic = warm_mic(cmd, settings, false, Duration::from_secs(60));
        let (first, first_block) = sink();
        let (stop1, _) = mic.start(first_block).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while !first.lock().unwrap().iter().any(|v| *v == 257) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        std::fs::write(&flag, b"1").unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while !first.lock().unwrap().iter().any(|v| *v == 514) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        let t = Instant::now();
        stop1().unwrap();
        assert!(t.elapsed() < Duration::from_millis(50), "auch der Stopp mit Grenze ist schnell: {:?}", t.elapsed());
        // Der erste Aufnahme-Block der Folgeaufnahme ist reiner Vorpuffer nach der Grenze; kein Rest des ersten Worts.
        std::thread::sleep(Duration::from_millis(220));
        let (second, second_block) = sink();
        let (stop2, pre) = mic.start(second_block).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while second.lock().unwrap().len() <= pre as usize && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        stop2().unwrap();
        let first = first.lock().unwrap().clone();
        let second = second.lock().unwrap().clone();
        assert!(first.iter().any(|s| *s == 257), "erste Aufnahme hatte das erste Wort");
        assert!(first.iter().any(|s| *s == 514), "späte Samples vor der Grenze gehören noch zur ersten Aufnahme");
        assert!(pre > 0, "Vorpuffer kam an");
        // Der übergebene Prefix der zweiten Aufnahme (erste `pre` Samples) sowie alles danach ist frei vom alten Wert.
        assert!(second[..pre as usize].iter().all(|s| *s == 514), "kein Rest-Audio des ersten Diktats im Vorpuffer");
        assert!(second.iter().all(|s| *s == 514), "zweite Aufnahme bleibt sauber");
    }

    #[test]
    fn verbose_recorder_diagnostics_never_stall_the_audio() {
        // 1 MB auf stderr (ein Vielfaches der 64-KiB-Pipe) und danach erst der Ton: ohne laufendes Leeren bliebe das Programm hängen
        let cmd = CaptureCommand { program: "sh", args: vec!["-c".into(), "head -c 1000000 /dev/zero | tr '\\0' 'x' >&2; echo ENDE >&2; head -c 4000 /dev/zero".into()] };
        let got = Arc::new(Mutex::new(Vec::new()));
        let sink = got.clone();
        let mut c = Capture::start(&cmd, Box::new(move |b| sink.lock().unwrap().extend_from_slice(b))).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while got.lock().unwrap().len() < 2000 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(got.lock().unwrap().len(), 2000, "der Ton kommt trotz Diagnose-Flut an");
        let deadline = Instant::now() + Duration::from_secs(5);
        while c.alive() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        let detail = c.stop().unwrap_err();
        assert!(detail.ends_with("ENDE") && detail.len() <= 500, "nur das Ende der Meldung bleibt: {}", detail.len());
    }

    #[test]
    fn stderr_tail_keeps_only_the_last_bytes() {
        let tail = Mutex::new(Vec::new());
        let input: Vec<u8> = (0..20_000u32).map(|i| (i % 251) as u8).collect();
        drain_tail(&input[..], &tail);
        let t = tail.lock().unwrap();
        assert_eq!(t.len(), STDERR_KEEP);
        assert_eq!(&t[..], &input[input.len() - STDERR_KEEP..]);
    }

    /// Mikrofon, das laufend 16 kHz Ton (Wert 257) liefert
    fn talking() -> CaptureCommand {
        device(1)
    }

    fn warm_mic(cmd: CaptureCommand, settings: Arc<Mutex<MicSettings>>, bluetooth: bool, warm_for: Duration) -> WarmMic {
        let s = settings.clone();
        WarmMic::new(move |_| Ok(MicChoice { cmd: cmd.clone(), bluetooth }), move || s.lock().unwrap().clone(), warm_for)
    }

    fn sink() -> (Arc<Mutex<Vec<i16>>>, OnBlock) {
        let got = Arc::new(Mutex::new(Vec::new()));
        let s = got.clone();
        (got, Box::new(move |b: &[i16]| s.lock().unwrap().extend_from_slice(b)))
    }

    fn wait_for_first_block(got: &Mutex<Vec<i16>>) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while got.lock().unwrap().is_empty() {
            assert!(Instant::now() < deadline, "kein Audioblock innerhalb von 5 s");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    #[test]
    fn microphone_is_probed_once_not_on_every_press() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 0 }));
        let mic = warm_mic(talking(), settings.clone(), false, Duration::from_secs(60));
        mic.prime();
        for _ in 0..3 {
            let (got, on_block) = sink();
            let (stop, pre) = mic.start(on_block).unwrap();
            wait_for_first_block(&got);
            stop().unwrap();
            assert_eq!(pre, 0, "ohne Vorpuffer kein Vorlauf");
            assert!(!got.lock().unwrap().is_empty());
            assert!(!mic.is_open(), "pre-roll 0: Mikrofon geht nach dem Diktat zu");
        }
        assert_eq!(mic.probes(), 1, "nur beim Start geprüft");
        settings.lock().unwrap().key = "usb-mic".into();
        let (stop, _) = mic.start(sink().1).unwrap();
        stop().unwrap();
        assert_eq!(mic.probes(), 2, "neue Einstellung: neu prüfen");
    }

    #[test]
    fn warm_microphone_prepends_the_pre_roll_and_closes_after_idle() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let mic = warm_mic(talking(), settings, false, Duration::from_millis(1500));
        let (_, on_block) = sink();
        let (stop, pre) = mic.start(on_block).unwrap();
        assert_eq!(pre, 0, "Kaltstart: noch kein Vorpuffer");
        std::thread::sleep(Duration::from_millis(100));
        stop().unwrap();
        assert!(mic.is_open(), "bleibt warm");
        std::thread::sleep(Duration::from_millis(500));
        let (got, on_block) = sink();
        let (stop, pre) = mic.start(on_block).unwrap();
        assert_eq!(pre, 4800, "300 ms vor dem Tastendruck");
        assert!(got.lock().unwrap().len() >= 4800 && got.lock().unwrap()[..4800].iter().all(|s| *s == 257));
        stop().unwrap();
        std::thread::sleep(Duration::from_millis(2500));
        assert!(!mic.is_open(), "nach der Leerlaufzeit wieder zu");
        assert_eq!(mic.probes(), 1);
    }

    #[test]
    fn bluetooth_never_stays_open_and_a_dead_recorder_is_reprobed() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "bt".into(), pre_roll_ms: 300 }));
        let mic = warm_mic(talking(), settings, true, Duration::from_secs(60));
        let (stop, _) = mic.start(sink().1).unwrap();
        stop().unwrap();
        assert!(!mic.is_open(), "Bluetooth: nie warm halten");

        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let dying = CaptureCommand { program: "sh", args: vec!["-c".into(), "head -c 3200 /dev/zero; echo 'Gerät weg' >&2".into()] };
        let mic = warm_mic(dying, settings, false, Duration::from_secs(60));
        let (stop, _) = mic.start(sink().1).unwrap();
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(stop(), Err("Gerät weg".into()));
        let (stop, _) = mic.start(sink().1).unwrap();
        let _ = stop();
        assert_eq!(mic.probes(), 2, "nach dem Ausfall neu geprüft");
    }

    /// Mikrofon, das laufend den Wert `byte` × 257 liefert (zwei angeschlossene Geräte unterscheidbar).
    /// Erzeugt einen 50-ms-Block einmal vor der Schleife, damit langsame CI-Runner nicht 30× pro Vorpuffer forken müssen.
    fn device(byte: u8) -> CaptureCommand {
        CaptureCommand {
            program: "sh",
            args: vec![
                "-c".into(),
                format!("chunk=$(head -c 1600 /dev/zero | tr '\\0' '\\{byte:o}'); while :; do printf '%s' \"$chunk\"; sleep 0.01; done"),
            ],
        }
    }

    #[test]
    fn switching_between_two_connected_microphones_is_picked_up_before_the_next_dictation() {
        let default = Arc::new(Mutex::new("usb-a".to_string()));
        let (d1, d2) = (default.clone(), default.clone());
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let s = settings.clone();
        let mic = WarmMic::new(
            move |_| Ok(MicChoice { cmd: if *d1.lock().unwrap() == "usb-a" { device(1) } else { device(2) }, bluetooth: false }),
            move || s.lock().unwrap().clone(),
            Duration::from_secs(60),
        )
        .with_fingerprint(move || Some(format!("{}|usb-a,usb-b", d2.lock().unwrap())));
        mic.prime();
        let (got, on_block) = sink();
        let (stop, _) = mic.start(on_block).unwrap();
        wait_for_first_block(&got);
        stop().unwrap();
        assert!(mic.is_open(), "bleibt warm auf Gerät A");
        assert!(got.lock().unwrap().iter().all(|s| *s == 257));
        assert_eq!(mic.probes(), 1);

        // beide bleiben angeschlossen, nur das Standardgerät wechselt: die warme Aufnahme von A darf nicht weiterlaufen
        *default.lock().unwrap() = "usb-b".into();
        let (got, on_block) = sink();
        let (stop, pre) = mic.start(on_block).unwrap();
        wait_for_first_block(&got);
        stop().unwrap();
        assert_eq!(mic.probes(), 2, "Geräteänderung: neu geprüft");
        assert_eq!(pre, 0, "kein Vorpuffer vom alten Gerät");
        let got = got.lock().unwrap();
        assert!(!got.is_empty() && got.iter().all(|s| *s == 514), "Ton kommt von Gerät B");
    }

    #[test]
    fn a_failed_reprobe_closes_the_warm_capture_instead_of_leaving_it_running() {
        let default = Arc::new(Mutex::new("usb-a".to_string()));
        let (d1, d2) = (default.clone(), default.clone());
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let s = settings.clone();
        let mic = WarmMic::new(
            move |_| if *d1.lock().unwrap() == "usb-a" { Ok(MicChoice { cmd: talking(), bluetooth: false }) } else { Err("kein Mikrofon".into()) },
            move || s.lock().unwrap().clone(),
            Duration::from_secs(60),
        )
        .with_fingerprint(move || Some(d2.lock().unwrap().clone()));
        let (stop, _) = mic.start(sink().1).unwrap();
        std::thread::sleep(Duration::from_millis(100));
        stop().unwrap();
        assert!(mic.is_open(), "warm mit 60 s Frist");
        // Gerät weg, die Neuwahl scheitert: die warme Aufnahme darf nicht ohne Frist weiterlaufen
        *default.lock().unwrap() = "keins".into();
        assert_eq!(mic.start(sink().1).err(), Some("kein Mikrofon".into()));
        assert!(!mic.is_open(), "sofort geschlossen");
        // Gerät wieder da: neu gewählt, Aufnahme läuft wieder
        *default.lock().unwrap() = "usb-a".into();
        let (stop, pre) = mic.start(sink().1).unwrap();
        assert_eq!(pre, 0, "kein Vorpuffer aus der geschlossenen Aufnahme");
        stop().unwrap();
        assert_eq!(mic.probes(), 3);
    }

    #[test]
    fn a_warm_capture_that_died_meanwhile_is_reprobed() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        // läuft eine Weile und endet dann von selbst (Gerät abgezogen, PipeWire neu gestartet)
        let short = CaptureCommand { program: "sh", args: vec!["-c".into(), "i=0; while [ $i -lt 30 ]; do head -c 320 /dev/zero; sleep 0.01; i=$((i+1)); done".into()] };
        let mic = warm_mic(short, settings, false, Duration::from_secs(60));
        let (stop, _) = mic.start(sink().1).unwrap();
        std::thread::sleep(Duration::from_millis(50));
        stop().unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while mic.is_open() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(15));
        }
        assert!(!mic.is_open(), "Aufnahme ist inzwischen ausgefallen");
        let (stop, _) = mic.start(sink().1).unwrap();
        let _ = stop();
        assert_eq!(mic.probes(), 2, "gemerkte Wahl verworfen");
    }

    #[test]
    fn repeated_dictations_rearm_one_timer_and_the_microphone_closes_after_the_last() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 300 }));
        let mic = warm_mic(talking(), settings, false, Duration::from_millis(1200));
        for _ in 0..4 {
            let (stop, _) = mic.start(sink().1).unwrap();
            std::thread::sleep(Duration::from_millis(50));
            stop().unwrap();
            std::thread::sleep(Duration::from_millis(400));
        }
        assert!(mic.is_open(), "letztes Diktat vor 0,4 s: noch warm");
        std::thread::sleep(Duration::from_millis(1500));
        assert!(!mic.is_open(), "nach der Leerlaufzeit des letzten Diktats zu");
        let named = std::fs::read_dir("/proc/self/task")
            .map(|d| d.flatten().filter(|t| std::fs::read_to_string(t.path().join("comm")).is_ok_and(|c| c.trim() == "tell-mic-timer")).count())
            .unwrap_or(1);
        assert!(named >= 1, "der Timer läuft als eigener, langlebiger Thread");
    }

    #[test]
    fn source_fingerprint_ignores_the_running_state_of_a_source() {
        let state = Arc::new(Mutex::new("SUSPENDED"));
        let st = state.clone();
        let r = ScriptedRunner::new(&["pactl"], move |c| {
            Ok(match c.args.first().map(String::as_str) {
                Some("get-default-source") => CmdOutput::ok("usb-a\n"),
                _ => CmdOutput::ok(&format!("1\tusb-b\tPipeWire\ts16le 1ch 16000Hz\t{0}\n2\tusb-a\tPipeWire\ts16le 1ch 16000Hz\t{0}\n", st.lock().unwrap())),
            })
        });
        let a = source_fingerprint(&r).unwrap();
        *state.lock().unwrap() = "RUNNING";
        assert_eq!(source_fingerprint(&r).unwrap(), a, "die eigene Aufnahme ändert nichts");
        assert_eq!(a, "usb-a|usb-a,usb-b");
        assert_eq!(source_fingerprint(&ScriptedRunner::ok(&[])), None);
    }

    #[test]
    fn wayland_focus_change_restores_clipboard_and_never_presses_the_paste_key() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let clip = Clipboard::new(TEXT, "alt");
        let seen = Arc::new(AtomicUsize::new(0));
        let (c_run, c_own, c_serve) = (clip.clone(), clip.clone(), clip.clone());
        let counter = seen.clone();
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| {
                Ok(match c.program.as_str() {
                    "hyprctl" => {
                        let n = counter.fetch_add(1, Ordering::SeqCst);
                        CmdOutput::ok(&format!("{{\"address\":\"0x{}\",\"class\":\"firefox\"}}", if n < 2 { 1 } else { 2 }))
                    }
                    _ => c_run.answer(c),
                })
            })
            .with_owner(move |c| Ok(Some(c_own.claim(c.stdin.as_deref().unwrap_or_default()))))
            .with_formats(move |f, expect| Ok(c_serve.serve(f, expect))),
        );
        let err = WaylandInjector::new(r.clone(), true).without_delays().insert("Grüße").unwrap_err();
        assert!(matches!(&err, InjectError::Aborted(_)), "{err}");
        assert!(
            r.calls().iter().all(|c| !(c.program == "wtype" && c.args.iter().any(|a| a == "-M"))),
            "keine Einfügen-Taste nach Fokuswechsel: {:?}",
            r.lines()
        );
        assert_eq!(clip.get().1, "alt", "Zwischenablage wird zurückgelegt");
    }

    #[test]
    fn ydotool_is_not_started_after_a_wtype_timeout_or_partial_typing() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        // Timeout beim Drücken der Einfügen-Taste: wtype könnte noch wirken -> kein ydotool-Fallback
        let clip = Clipboard::new(TEXT, "alt");
        let (c_run, c_own) = (clip.clone(), clip.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype", "ydotool"], move |c| {
                Ok(match c.program.as_str() {
                    "hyprctl" => CmdOutput::ok("{\"class\":\"firefox\"}"),
                    "wtype" => return Err(io::Error::new(io::ErrorKind::TimedOut, "wtype hängt")),
                    _ => c_run.answer(c),
                })
            })
            .with_owner(move |c| Ok(Some(c_own.claim(c.stdin.as_deref().unwrap_or_default())))),
        );
        let err = WaylandInjector::new(r.clone(), true).without_delays().insert("Grüße").unwrap_err();
        assert!(matches!(&err, InjectError::Spawn { program, .. } if program == "wtype"), "{err}");
        assert!(r.calls().iter().all(|c| c.program != "ydotool"), "kein blindes ydotool nach Timeout: {:?}", r.lines());

        // Fehler nach dem ersten getippten Stück: ydotool würde den ganzen Text doppeln
        let long = "a".repeat(TYPE_CHUNK_CHARS + 5);
        let seen = Arc::new(AtomicUsize::new(0));
        let counter = seen.clone();
        let r = Arc::new(ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype", "ydotool"], move |c| {
            match c.program.as_str() {
                "hyprctl" => Ok(CmdOutput::ok("{\"class\":\"firefox\"}")),
                "wl-paste" => {
                    if c.args.first().map(String::as_str) == Some("--list-types") {
                        Ok(CmdOutput::ok("image/png\n"))
                    } else {
                        Ok(CmdOutput::ok("Bild"))
                    }
                }
                "wtype" => {
                    let n = counter.fetch_add(1, Ordering::SeqCst);
                    if n > 0 {
                        Err(io::Error::new(io::ErrorKind::TimedOut, "wtype hängt"))
                    } else {
                        Ok(CmdOutput::default())
                    }
                }
                _ => Ok(CmdOutput::default()),
            }
        }));
        let err = WaylandInjector::new(r.clone(), true).without_delays().insert(&long).unwrap_err();
        assert!(matches!(&err, InjectError::MaybePartial(_)), "{err}");
        assert!(r.calls().iter().all(|c| c.program != "ydotool"), "kein ydotool nach begonnenem Tippen: {:?}", r.lines());
        let typed: Vec<_> = r.calls().into_iter().filter(|c| c.program == "wtype").collect();
        assert_eq!(typed.len(), 2, "genau ein erfolgreiches und ein abgebrochenes Stück");
    }

    #[test]
    fn ydotool_only_with_protected_password_clipboard_never_presses_keys_and_keeps_text() {
        let clip = Clipboard::new("text/plain\nx-kde-passwordManagerHint\n", "mein passwort");
        let r = with_clipboard(&clip, &["wl-copy", "wl-paste", "ydotool"], "firefox", &[]);
        let text: String = (0..401).map(|i| char::from(b'a' + (i % 26) as u8)).collect();
        let err = WaylandInjector::new(r.clone(), true).without_delays().insert(&text).unwrap_err();
        assert!(matches!(err, InjectError::Unsupported(_)), "{err}");
        assert!(err.to_string().contains("gesichert"), "{err}");
        assert_eq!(clip.get(), ("text/plain\nx-kde-passwordManagerHint\n".into(), "mein passwort".into()), "Zwischenablage unberührt");
        assert!(r.calls().iter().all(|c| c.program != "ydotool"), "ydotool darf weder drücken noch tippen: {:?}", r.lines());
        assert!(r.calls().iter().all(|c| c.program != "wl-copy" && c.program != "tell"), "keine Clipboard-Änderung: {:?}", r.lines());
        assert!(r.calls().iter().all(|c| !(c.program == "wtype")), "kein wtype-Fallback: {:?}", r.lines());
    }

    #[test]
    fn wayland_restore_false_does_not_wait_the_650ms_restore_delay() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = with_clipboard(&clip, &["wl-copy", "wl-paste", "wtype"], "firefox", &[]);
        let mut w = WaylandInjector::new(r, true);
        w.restore_clipboard = false;
        w.restore_delay = Duration::from_millis(650);
        let t = Instant::now();
        w.insert("Diktat").unwrap();
        assert!(t.elapsed() < Duration::from_millis(120), "650 ms müssen komplett weg sein: {:?}", t.elapsed());
        assert_eq!(clip.get().1, "Diktat", "ohne Restore bleibt das Diktat liegen");
    }

    #[test]
    fn wayland_background_restore_returns_immediately_and_restores_in_order() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = with_clipboard(&clip, &["wl-copy", "wl-paste", "wtype"], "firefox", &[]);
        let mut w = WaylandInjector::new(r.clone(), true);
        w.restore_delay = Duration::from_millis(500);
        let t = Instant::now();
        w.insert("Erstes Diktat").unwrap();
        assert!(t.elapsed() < Duration::from_millis(350), "Worker wartet nicht auf Restore: {:?}", t.elapsed());
        assert_eq!(clip.get().1, "Erstes Diktat", "Restore läuft im Hintergrund");
        // zweites Diktat sofort: wartet vor dem Lesen des Backups auf den geordneten Abschluss des ersten
        w.insert("Zweites Diktat").unwrap();
        assert_eq!(clip.get().1, "Zweites Diktat");
        let deadline = Instant::now() + Duration::from_secs(2);
        while clip.get().1 != "alt" && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(clip.get().1, "alt", "nach beiden Diktaten steht der ursprüngliche Inhalt wieder da");
        assert!(r.lines().iter().filter(|l| l.as_str() == "wtype -M ctrl -k v -m ctrl").count() == 2);
    }

    #[test]
    fn vanished_wayland_focus_before_input_aborts_without_touching_clipboard() {
        let clip = Clipboard::new(TEXT, "alt");
        let r = with_clipboard(&clip, &["wl-copy", "wl-paste", "wtype"], "firefox", &[]);
        let err = WaylandInjector::new(r.clone(), true).without_delays().insert_at("Diktat", Some("window-a")).unwrap_err();
        assert!(matches!(err, InjectError::Aborted(_)), "{err}");
        assert_eq!(clip.get().1, "alt", "Zwischenablage unberührt");
        assert!(r.calls().iter().all(|c| !(c.program == "wtype")), "keine Taste bei fehlendes Ziel: {:?}", r.lines());
    }

    #[test]
    fn a_restore_warning_from_the_paste_reaches_the_caller() {
        let clip = Clipboard::new("text/html\n", "alt");
        let (c1, c2) = (clip.clone(), clip.clone());
        let r = Arc::new(
            ScriptedRunner::new(&["wl-copy", "wl-paste", "wtype"], move |c| Ok(if c.program == "hyprctl" { CmdOutput::ok("{}") } else if c.program == "wtype" { CmdOutput::default() } else { c1.answer(c) }))
                .with_owner(move |c| Ok(Some(c2.claim(c.stdin.as_deref().unwrap_or_default()))))
                .with_formats(|_, _| Err(io::Error::other("Compositor weg"))),
        );
        let w = WaylandInjector::new(r, true).without_delays();
        w.insert("Grüße").unwrap();
        let warning = w.take_warning().expect("Hinweis kommt beim Dienst an");
        assert!(warning.contains("nicht wiederhergestellt"), "{warning}");
    }
}
