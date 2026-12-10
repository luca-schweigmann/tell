//! Linux-Desktop: Mikrofonaufnahme über PipeWire (`pw-record`) oder ALSA (`arecord`) und Einfügen unter Wayland.
//!
//! Einfügen endet immer mit erreichbarem Text: Taste im Terminal `Strg+Umschalt+V`, sonst `Strg+V`; scheitert die Taste,
//! liegt der Text in der Zwischenablage und der Fehler sagt, wie es weitergeht. Ein kopiertes Bild oder Dateien verdrängt er nie.

use super::injector::{backup, Backup, InjectError, PasteChord, TextInjector, WtypeInjector, PASTE_RESTORE_DELAY};
use super::mic::MicError;
use super::runner::{CmdOutput, CommandRunner, RunOptions};
use crate::preroll::{samples_for, Ring};
use std::io::{self, Read};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

// MARK: Aufnahme

pub type OnBlock = Box<dyn FnMut(&[i16]) + Send>;

pub use super::mic::{capture_command, CaptureCommand};

/// Laufende Aufnahme. Jeder Block (höchstens 100 ms) geht sofort an `on_block`.
pub struct Capture {
    child: Child,
    reader: JoinHandle<()>,
    /// Liest `stderr` des Aufnahmeprogramms laufend leer (sonst füllt ausführliche PipeWire-/ALSA-Diagnose die Pipe, und die
    /// Aufnahme blockiert mitten im Diktat) und behält nur die letzten `STDERR_KEEP` Bytes
    stderr_tail: Arc<Mutex<Vec<u8>>>,
    stderr_reader: JoinHandle<()>,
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
    /// Was nach dem Loslassen noch im Puffer von Mikrofon und PipeWire steckt
    pub const TAIL: Duration = Duration::from_millis(60);

    /// Läuft das Aufnahmeprogramm noch?
    pub fn alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn start(cmd: &CaptureCommand, mut on_block: OnBlock) -> io::Result<Self> {
        let mut child = Command::new(cmd.program).args(&cmd.args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
        let mut stdout = child.stdout.take().expect("stdout ist eine Pipe");
        let stderr = child.stderr.take().expect("stderr ist eine Pipe");
        let stderr_tail = Arc::new(Mutex::new(Vec::new()));
        let sink = stderr_tail.clone();
        let stderr_reader = std::thread::spawn(move || drain_tail(stderr, &sink));
        let reader = std::thread::spawn(move || {
            let mut bytes = Vec::with_capacity(3200);
            loop {
                bytes.clear();
                if stdout.by_ref().take(3200).read_to_end(&mut bytes).is_err() || bytes.len() < 2 {
                    return;
                }
                let pcm: Vec<i16> = bytes.chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect();
                on_block(&pcm);
            }
        });
        Ok(Self { child, reader, stderr_tail, stderr_reader })
    }

    /// Beenden, ohne das letzte Wort abzuschneiden. `Err`, wenn das Aufnahmeprogramm schon vorher ausgefallen war.
    pub fn stop(mut self) -> Result<(), String> {
        std::thread::sleep(Self::TAIL);
        let died = self.child.try_wait().ok().flatten().is_some();
        if !died {
            // SIGTERM statt kill(): das Programm leert seinen Puffer noch in die Pipe
            unsafe { libc::kill(self.child.id() as libc::pid_t, libc::SIGTERM) };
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
    route: Arc<Mutex<Route>>,
}

/// Wohin die Blöcke gehen: während eines Diktats an die Aufnahme, sonst in den Vorpuffer
struct Route {
    ring: Ring,
    live: Option<OnBlock>,
}

impl WarmMic {
    pub fn new(
        probe: impl Fn(&MicSettings) -> Result<MicChoice, String> + Send + Sync + 'static,
        settings: impl Fn() -> MicSettings + Send + Sync + 'static,
        warm_for: Duration,
    ) -> Self {
        let shared = Arc::new(Shared { state: Mutex::default(), wake: Condvar::new() });
        let timer = shared.clone();
        std::thread::Builder::new().name("tell-mic-timer".into()).spawn(move || Self::timer(&timer)).expect("Timer-Thread des Mikrofons");
        Self { shared, probe: Box::new(probe), settings: Box::new(settings), fingerprint: None, warm_for }
    }

    /// Geräte-Fingerabdruck (`None`: unbekannt, dann zählt er nicht). Ändert er sich, wird vor der nächsten Aufnahme neu geprüft.
    pub fn with_fingerprint(mut self, f: impl Fn() -> Option<String> + Send + Sync + 'static) -> Self {
        self.fingerprint = Some(Box::new(f));
        self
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
        let route = Arc::new(Mutex::new(Route { ring: Ring::new(capacity), live: None }));
        let sink = route.clone();
        let capture = Capture::start(
            cmd,
            Box::new(move |pcm| {
                let mut r = sink.lock().unwrap();
                match r.live.as_mut() {
                    Some(on_block) => on_block(pcm),
                    None => r.ring.push(pcm),
                }
            }),
        )?;
        Ok(Running { capture, cmd: cmd.clone(), route })
    }

    /// Aufnahme beginnen. Gibt das Beenden zurück und wie viele Samples Vorpuffer als erster Block kamen.
    pub fn start(&self, mut on_block: OnBlock) -> Result<(StopMic, u64), String> {
        let settings = (self.settings)();
        let capacity = samples_for(settings.pre_roll_ms, RATE);
        // außerhalb des Locks: fragt PipeWire/PulseAudio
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
        let pre_roll = {
            let mut route = running.route.lock().unwrap();
            route.ring.set_capacity(capacity);
            let prefix = route.ring.take();
            if !prefix.is_empty() {
                on_block(&prefix);
            }
            route.live = Some(on_block);
            prefix.len() as u64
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
            std::thread::sleep(Capture::TAIL);
            let alive = r.capture.alive();
            r.route.lock().unwrap().live = None;
            if alive {
                st.close_at = Some((Instant::now() + warm_for, generation));
                shared.wake.notify_all();
                return Ok(());
            }
        }
        let r = st.running.take().expect("oben geprüft");
        let route = r.route.clone();
        let result = r.capture.stop(); // der Rest im Puffer geht noch an die Aufnahme
        route.lock().unwrap().live = None;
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
                    let now = Instant::now();
                    if now < at {
                        st = shared.wake.wait_timeout(st, at - now).unwrap().0;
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
    let default = runner.run("pactl", &["get-default-source"], &RunOptions::default()).ok().filter(CmdOutput::success)?.stdout_str();
    let list = runner.run("pactl", &["list", "short", "sources"], &RunOptions::default()).ok().filter(CmdOutput::success)?.stdout_str();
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

pub struct WaylandInjector {
    runner: Arc<dyn CommandRunner>,
    hyprland: bool,
    /// Einfügen-Taste außerhalb von Terminals
    pub paste_chord: PasteChord,
    pub restore_clipboard: bool,
    /// Wartezeit nach der Einfügen-Taste, bevor die alte Zwischenablage zurückkommt (`paste-restore-delay`)
    pub restore_delay: Duration,
    delays: bool,
    warning: Mutex<Option<String>>,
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
            warning: Mutex::new(None),
        }
    }

    /// Ohne Wartezeiten (Tests)
    pub fn without_delays(mut self) -> Self {
        self.delays = false;
        self
    }

    fn terminal_focused(&self) -> bool {
        if !self.hyprland {
            return false;
        }
        let Ok(out) = self.runner.run("hyprctl", &["activewindow", "-j"], &RunOptions::default()) else { return false };
        let window: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap_or_default();
        let class = window["class"].as_str().unwrap_or_default().to_lowercase();
        TERMINALS.contains(&class.as_str())
    }

    fn paste(&self, keys: Arc<dyn CommandRunner>, chord: PasteChord, text: &str) -> Result<(), InjectError> {
        let mut w = WtypeInjector::new(keys);
        w.after_paste = self.restore_delay;
        if !self.delays {
            w = w.without_delays();
        }
        w.paste_chord = chord;
        w.restore_clipboard = self.restore_clipboard;
        let result = w.insert(text);
        if let Some(warning) = w.take_warning() {
            *self.warning.lock().unwrap() = Some(warning);
        }
        result
    }
}

impl TextInjector for WaylandInjector {
    fn name(&self) -> &'static str {
        "wayland"
    }

    fn take_warning(&self) -> Option<String> {
        self.warning.lock().unwrap().take()
    }

    fn insert(&self, text: &str) -> Result<(), InjectError> {
        *self.warning.lock().unwrap() = None;
        if !self.runner.exists("wl-copy") {
            return Err(InjectError::Unsupported("Zum Einfügen fehlt das Paket wl-clipboard. Dein Text ist gesichert: tell recover".into()));
        }
        let chord = if self.terminal_focused() { PasteChord::CtrlShiftV } else { self.paste_chord };
        if self.runner.exists("wtype") && self.paste(self.runner.clone(), chord, text).is_ok() {
            return Ok(());
        }
        if self.runner.exists("ydotool") && self.paste(Arc::new(Ydotool { inner: self.runner.clone(), chord }), chord, text).is_ok() {
            return Ok(());
        }
        let hint = if self.runner.exists("wtype") || self.runner.exists("ydotool") { "" } else { " Damit Tell selbst einfügt, installiere wtype oder ydotool." };
        // nur über leere oder reine Text-Zwischenablage legen: Bild, HTML oder Dateien verdrängt das Diktat nie
        if !matches!(backup(&*self.runner, false), Ok(Some(Backup::Empty | Backup::Text(_)))) {
            return Err(InjectError::Unsupported(format!("Einfügen ging nicht. Dein Diktat ist im Verlauf gesichert (tell recover), deine Zwischenablage ist unverändert.{hint}")));
        }
        let copy = RunOptions { stdin: Some(text.as_bytes().to_vec()), capture: false, ..Default::default() };
        let copied = self.runner.run("wl-copy", &["--type", "text/plain;charset=utf-8"], &copy).is_ok_and(|o| o.success());
        if !copied {
            return Err(InjectError::Unsupported("Einfügen ging nicht. Dein Text ist gesichert: tell recover".into()));
        }
        let key = match chord {
            PasteChord::CtrlV => "Strg+V",
            PasteChord::CtrlShiftV => "Strg+Umschalt+V",
            PasteChord::ShiftInsert => "Umschalt+Einfg",
        };
        Err(InjectError::Unsupported(format!("Dein Text liegt in der Zwischenablage, füge ihn mit {key} ein.{hint}")))
    }
}

/// Lässt `WtypeInjector` (Zwischenablage sichern, einfügen, wiederherstellen) die Taste mit `ydotool` drücken. Nötig, wo der
/// Compositor das virtuelle Tastatur-Protokoll von `wtype` nicht kennt (GNOME, KDE).
struct Ydotool {
    inner: Arc<dyn CommandRunner>,
    chord: PasteChord,
}

impl CommandRunner for Ydotool {
    fn run(&self, program: &str, args: &[&str], opts: &RunOptions) -> io::Result<CmdOutput> {
        if program != "wtype" {
            return self.inner.run(program, args, opts);
        }
        if args.first() == Some(&"--") {
            // `ydotool type` kennt nur US-Tasten und würde Umlaute verfälschen
            return Ok(CmdOutput::fail(1, "ydotool tippt keine Umlaute"));
        }
        // Linux-Tastencodes: 29 Strg, 42 Umschalt, 47 V, 110 Einfg
        let keys: &[&str] = match self.chord {
            PasteChord::CtrlV => &["key", "29:1", "47:1", "47:0", "29:0"],
            PasteChord::CtrlShiftV => &["key", "29:1", "42:1", "47:1", "47:0", "42:0", "29:0"],
            PasteChord::ShiftInsert => &["key", "42:1", "110:1", "110:0", "42:0"],
        };
        self.inner.run("ydotool", keys, opts)
    }

    fn exists(&self, program: &str) -> bool {
        self.inner.exists(if program == "wtype" { "ydotool" } else { program })
    }

    fn own_selection(&self, program: &str, args: &[&str], stdin: &[u8]) -> io::Result<Option<Box<dyn super::runner::SelectionOwner>>> {
        self.inner.own_selection(program, args, stdin)
    }

    fn serves_formats(&self) -> bool {
        self.inner.serves_formats()
    }

    fn serve_formats(&self, formats: &[(String, Vec<u8>)], expect: Option<&[u8]>) -> io::Result<bool> {
        self.inner.serve_formats(formats, expect)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::injector::fake::{Clipboard, TEXT};
    use crate::platform::runner::ScriptedRunner;
    use std::sync::Mutex;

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
        assert!(msg.contains("wl-clipboard") && msg.contains("tell recover"), "{msg}");
        let msg = insert(&desktop(&["wl-copy", "wl-paste"], "firefox", &["wl-copy"])).unwrap_err().to_string();
        assert!(msg.contains("tell recover"), "{msg}");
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
    fn verbose_recorder_diagnostics_never_stall_the_audio() {
        // 1 MB auf stderr (ein Vielfaches der 64-KiB-Pipe) und danach erst der Ton: ohne laufendes Leeren bliebe das Programm hängen
        let cmd = CaptureCommand { program: "sh", args: vec!["-c".into(), "head -c 1000000 /dev/zero | tr '\\0' 'x' >&2; head -c 4000 /dev/zero; echo ENDE >&2".into()] };
        let got = Arc::new(Mutex::new(Vec::new()));
        let sink = got.clone();
        let c = Capture::start(&cmd, Box::new(move |b| sink.lock().unwrap().extend_from_slice(b))).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while got.lock().unwrap().len() < 2000 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(got.lock().unwrap().len(), 2000, "der Ton kommt trotz Diagnose-Flut an");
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

    #[test]
    fn microphone_is_probed_once_not_on_every_press() {
        let settings = Arc::new(Mutex::new(MicSettings { key: "auto".into(), pre_roll_ms: 0 }));
        let mic = warm_mic(talking(), settings.clone(), false, Duration::from_secs(60));
        mic.prime();
        for _ in 0..3 {
            let (got, on_block) = sink();
            let (stop, pre) = mic.start(on_block).unwrap();
            std::thread::sleep(Duration::from_millis(150));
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
        std::thread::sleep(Duration::from_millis(150));
        stop().unwrap();
        assert!(mic.is_open(), "bleibt warm auf Gerät A");
        assert!(got.lock().unwrap().iter().all(|s| *s == 257));
        assert_eq!(mic.probes(), 1);

        // beide bleiben angeschlossen, nur das Standardgerät wechselt: die warme Aufnahme von A darf nicht weiterlaufen
        *default.lock().unwrap() = "usb-b".into();
        let (got, on_block) = sink();
        let (stop, pre) = mic.start(on_block).unwrap();
        std::thread::sleep(Duration::from_millis(150));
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
        std::thread::sleep(Duration::from_millis(800));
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
