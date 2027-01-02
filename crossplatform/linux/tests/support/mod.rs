//! Gemeinsame Helfer: HTTP von Hand (kein Client, der Header ergänzt) und ein echter Diktat-Dienst mit ersetztem Mikrofon,
//! Modell und Einfügen
#![allow(dead_code)]

pub mod keyring;

use serde_json::{json, Value};
use std::{
    io::{Read, Write},
    net::TcpStream,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU8, Ordering::SeqCst},
        Arc, Mutex,
    },
    thread::JoinHandle,
    time::{Duration, Instant},
};
use tell_core::{
    asr::{AsrEngine, AsrError},
    cli::dictation_rules,
    daemon::{request, Daemon, DaemonError, End, Services, Started, StopCapture, Stopper},
    platform::{CmdOutput, HotkeyBackend, InjectError, ScriptedRunner, TextInjector},
};
use tell_linux::relay_http::CurlHttp;

pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Self(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1)
    }
    pub fn below(&mut self, n: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 16) as usize % n
    }
}

pub fn eventually(what: &str, check: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !check() {
        assert!(Instant::now() < deadline, "nicht eingetreten: {what}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

pub struct Reply {
    pub code: u16,
    pub head: String,
    pub body: String,
}

impl Reply {
    pub fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap_or(Value::Null)
    }
    pub fn header(&self, name: &str) -> Option<&str> {
        self.head.lines().find_map(|l| l.split_once(": ").filter(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v))
    }
}

pub fn http(port: u16, method: &str, path: &str, headers: &[(&str, &str)], body: &Value) -> Reply {
    let body = if body.is_null() { String::new() } else { body.to_string() };
    let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
    let extra: String = headers.iter().map(|(k, v)| format!("{k}: {v}\r\n")).collect();
    write!(s, "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n{extra}\r\n{body}", body.len()).unwrap();
    let mut raw = String::new();
    s.read_to_string(&mut raw).unwrap();
    let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
    Reply { code: head.split(' ').nth(1).and_then(|c| c.parse().ok()).unwrap_or(0), head: head.into(), body: body.into() }
}

pub fn recordings(home: &Path) -> PathBuf {
    home.join("data/recordings")
}

/// Was das Zielfenster mit dem nächsten Einfügen macht
pub const PASTE_OK: u8 = 0;
pub const PASTE_REFUSED: u8 = 1;
pub const PASTE_FOCUS_GONE: u8 = 2;

#[derive(Clone, Default)]
pub struct World {
    pub said: Arc<Mutex<String>>,
    pub pasted: Arc<Mutex<Vec<String>>>,
    pub paste: Arc<AtomicU8>,
}

impl TextInjector for World {
    fn name(&self) -> &'static str {
        "test"
    }
    fn insert(&self, text: &str) -> Result<(), InjectError> {
        match self.paste.load(SeqCst) {
            PASTE_REFUSED => Err(InjectError::Unsupported("geht hier nicht".into())),
            PASTE_FOCUS_GONE => Err(InjectError::Aborted("Fenster gewechselt".into())),
            _ => {
                self.pasted.lock().unwrap().push(text.into());
                Ok(())
            }
        }
    }
}

impl AsrEngine for World {
    fn name(&self) -> String {
        "test".into()
    }
    fn transcribe(&self, samples: &[f32], _: u32) -> Result<String, AsrError> {
        let silence = samples.iter().all(|s| *s == 0.0); // Aufwärmen
        Ok(if silence { String::new() } else { self.said.lock().unwrap().clone() })
    }
}

/// Echter Dienst auf `socket`; die Regeln (Inkognito) liest er bei jedem Diktat aus `<home>/config.json`
pub struct Service {
    pub world: World,
    pub socket: PathBuf,
    stopper: Stopper,
    thread: JoinHandle<Result<End, DaemonError>>,
}

impl Service {
    pub fn start(home: &Path, socket: &Path, world: World) -> Self {
        let engine = world.clone();
        let d = Daemon::bind(socket, Services {
            recordings: recordings(home),
            load_engine: Box::new(move || Ok(Arc::new(engine))),
            capture: Box::new(|mut on_block| {
                on_block(&[2000; 8000]);
                let stop: StopCapture = Box::new(|| Ok(()));
                Ok(Started { stop, pre_roll: 0 })
            }),
            post: Box::new(|raw| raw.to_string()),
            injector: Box::new(world.clone()),
            notify: Box::new(|_| {}),
            patience: Duration::from_secs(30),
        })
        .unwrap();
        let desktop = ScriptedRunner::new(&["hyprctl"], |c| {
            Ok(CmdOutput::ok(&match c.args[0].as_str() {
                "activewindow" => json!({"address": "0x1", "class": "firefox"}).to_string(),
                "locked" => json!({"locked": false}).to_string(),
                _ => "ok".into(),
            }))
        });
        d.set_rules(dictation_rules(home, HotkeyBackend::Hyprland, Arc::new(desktop)));
        let s = Self { world, socket: socket.into(), stopper: d.stopper(), thread: std::thread::spawn(move || d.run()) };
        eventually("Modell bereit", || s.ask("status")["model"] == "ready");
        s
    }
    pub fn ask(&self, cmd: &str) -> Value {
        request(&self.socket, cmd).unwrap()
    }
    pub fn dictate(&self, text: &str) -> Value {
        *self.world.said.lock().unwrap() = text.into();
        assert_eq!(self.ask("start")["ok"], true);
        self.ask("stop")
    }
    pub fn stop(self) {
        self.stopper.stop();
        self.thread.join().unwrap().unwrap();
    }
}

// MARK: Relay mit TLS

/// `relay.py`: echtes TLS auf 127.0.0.1, spricht das Relay und den Video-Server
pub struct Relay {
    pub dir: tempfile::TempDir,
    child: std::process::Child,
}

impl Relay {
    pub fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/support/relay.py");
        let child = std::process::Command::new("python3").arg("-I").arg(script).arg(dir.path()).spawn().expect("python3");
        let relay = Self { dir, child };
        eventually("Relay bereit", || relay.path("port").exists());
        relay
    }
    pub fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }
    pub fn mode(&self, mode: &str) {
        std::fs::write(self.path("mode"), mode).unwrap();
    }
    pub fn log(&self) -> Vec<Value> {
        std::fs::read_to_string(self.path("log")).unwrap_or_default().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
    }
    pub fn argv(&self) -> String {
        std::fs::read_to_string(self.path("argv")).unwrap_or_default()
    }
    /// Der Zugang aus dem Produkt, nur mit dem `curl`, das hierher führt
    pub fn client(&self, home: &Path) -> CurlHttp {
        CurlHttp { program: self.path("bin/curl"), ..CurlHttp::new(home) }
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
