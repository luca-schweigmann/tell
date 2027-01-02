//! Nahtstellen zwischen Tell für Windows und dem OS-neutralen Server-Crate `tell-desktop`: gleiche Oberfläche, gleiche
//! Version, und jede Stelle, an der sich eine Plattform einhängt, wirkt wirklich.
//!
//! Call-Hinweis als Modell gegen das echte `MeetingsExtension::poll_calls` (Zufallsläufe). Invarianten:
//!   I1  Die native Kapsel entsteht höchstens einmal und nie vor dem ersten erkannten Call.
//!   I2  Während einer Aufnahme gibt es keinen Hinweis, die Kapsel erfährt davon, und die Erkennung vergisst alles.
//!   I3  Sonst zeigen Rückgabe und Kapsel genau den Call aus dem Modell.
//!   I4  Die Kapsel startet genau dann ein Meeting, wenn keines läuft.
//!
//! RED→GREEN-Mutationen (in `../tell-desktop/src`, jede einzeln):
//!   extensions/meetings.rs  `watcher.reset();` entfernen                                           → I2
//!   extensions/meetings.rs  `self.update_hint(None, true);` entfernen                              → I2
//!   extensions/meetings.rs  `None if call.is_none() => return,` entfernen                          → I1
//!   server.rs               `self.platform.check_hotkey(…)` durch `Ok::<(), String>(())` ersetzen  → `check_hotkey`-Test

use serde_json::{json, Value};
use std::{
    io,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
use tell_core::platform::{windows::KeyStep, Chord};
use tell_win::{
    calls::{CallDetector, CallHint, CallProvider, DetectedCall, HintNotice, HintStart},
    extensions::{ActiveMeetingHandle, MeetingLauncher, MeetingsExtension},
    insert::{wait_for_free_modifiers, ClipboardContent, ClipboardToken, InsertOs, WindowId},
    meetings::{ConsentChannel, Meeting, MeetingPrivacy, MeetingSession},
    server::{App, Extension, Extensions, Platform, Port, Server},
};

#[test]
fn windows_serves_the_shared_ui_and_matches_the_desktop_version() {
    use std::io::{Read, Write};

    let home = tempfile::tempdir().unwrap();
    let server = Server::start_on(App::new(home.path(), Arc::new(Defaults), Extensions::default()), Port::Exact(0)).unwrap();
    let host = server.url.strip_prefix("http://").unwrap();
    let mut stream = std::net::TcpStream::connect(host).unwrap();
    write!(stream, "GET {} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n", server.ui_path).unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).unwrap();
    let (headers, html) = response.split_once("\r\n\r\n").unwrap();
    assert!(headers.starts_with("HTTP/1.1 200 "));
    assert!(html == tell_desktop::INDEX_HTML.replacen("__TELL_TOKEN__", server.token(), 1), "ausgelieferte Oberfläche weicht ab");
    assert!(html.len() > 100_000, "Ersatzseite statt der echten Oberfläche");
    assert_eq!(tell_desktop::VERSION, env!("CARGO_PKG_VERSION"));
}

// MARK: Platform

struct Defaults;
impl Platform for Defaults {}

#[derive(Default)]
struct Other {
    path_dirs: Mutex<Vec<PathBuf>>,
    path_fails: bool,
}
impl Platform for Other {
    fn check_hotkey(&self, _: &Chord) -> Result<(), String> {
        Err("Diese Oberfläche belegt keine Tasten.".into())
    }
    fn add_cli_to_path(&self, dir: &Path) -> io::Result<bool> {
        self.path_dirs.lock().unwrap().push(dir.to_path_buf());
        if self.path_fails {
            return Err(io::Error::other("kein Profil"));
        }
        Ok(true)
    }
}

#[test]
fn the_platform_decides_which_hotkeys_are_allowed() {
    let home = tempfile::tempdir().unwrap();
    let body = json!({"hotkey": "ctrl+alt+d"});
    let other = App::new(home.path(), Arc::new(Other::default()), Extensions::default());
    let error = other.route("POST", "/api/config", &body).unwrap_err();
    assert_eq!((error.0, error.1.as_str()), (400, "Diese Oberfläche belegt keine Tasten."));

    let windows = App::new(home.path(), Arc::new(Defaults), Extensions::default());
    assert_eq!(windows.route("POST", "/api/config", &body).unwrap()["hotkey"], "ctrl+alt+d");
}

#[test]
fn installing_the_cli_asks_the_platform_for_the_path() {
    let home = tempfile::tempdir().unwrap();
    let install = |platform: Arc<Other>| App::new(home.path(), platform, Extensions::default()).route("POST", "/api/agents/cli/install", &Value::Null);

    let ok = Arc::new(Other::default());
    let reply = install(ok.clone()).unwrap();
    assert_eq!(reply["pathAdded"], true);
    assert_eq!(*ok.path_dirs.lock().unwrap(), [PathBuf::from(reply["dir"].as_str().unwrap())]);

    let error = install(Arc::new(Other { path_fails: true, ..Other::default() })).unwrap_err();
    assert_eq!((error.0, error.1.as_str()), (500, "Kommandozeile nicht eingerichtet: kein Profil"));

    let plain = App::new(home.path(), Arc::new(Defaults), Extensions::default());
    assert_eq!(plain.route("POST", "/api/agents/cli/install", &Value::Null).unwrap()["pathAdded"], false);
}

// MARK: InsertOs

/// Umschalttaste hängt, bis die Plattform sie auf ihre eigene Art loslässt
struct StuckShift(Mutex<Vec<u16>>);
impl InsertOs for StuckShift {
    fn held_modifiers(&self) -> Vec<u16> {
        self.0.lock().unwrap().clone()
    }
    fn release_modifiers(&self, held: &[u16]) -> Result<(), String> {
        self.0.lock().unwrap().retain(|vk| !held.contains(vk));
        Ok(())
    }
    fn send_keys(&self, _: &[KeyStep]) -> Result<(), String> {
        panic!("Windows-Tastenfolge trotz eigenem Loslassen")
    }
    fn sleep(&self, _: Duration) {}
    fn foreground(&self) -> Option<WindowId> {
        unreachable!()
    }
    fn is_elevated(&self, _: WindowId) -> bool {
        unreachable!()
    }
    fn type_text(&self, _: &str) -> Result<(), String> {
        unreachable!()
    }
    fn read_clipboard(&self) -> (ClipboardContent, u32) {
        unreachable!()
    }
    fn write_clipboard(&self, _: &str, _: bool, _: Option<u32>) -> Result<Option<ClipboardToken>, String> {
        unreachable!()
    }
    fn promote_clipboard(&self, _: &str, _: ClipboardToken) -> Result<Option<ClipboardToken>, String> {
        unreachable!()
    }
    fn restore_clipboard(&self, _: &ClipboardContent, _: ClipboardToken) -> Result<bool, String> {
        unreachable!()
    }
    fn send_paste(&self) -> Result<(), String> {
        unreachable!()
    }
}

#[test]
fn a_platform_releases_stuck_modifiers_its_own_way() {
    assert!(wait_for_free_modifiers(&StuckShift(Mutex::new(vec![0x10]))));
}

// MARK: Call-Hinweis

struct Recording(MeetingSession, String);
impl ActiveMeetingHandle for Recording {
    fn id(&self) -> &str {
        &self.1
    }
    fn title(&self) -> &str {
        "Test"
    }
    fn started(&self) -> f64 {
        self.0.meeting().started
    }
    fn privacy(&self) -> MeetingPrivacy {
        self.0.meeting().privacy
    }
    fn levels(&self) -> (f32, f32, Option<String>) {
        (0., 0., None)
    }
    fn mark(&mut self, _: String) -> Result<(), String> {
        Ok(())
    }
    fn stop(self: Box<Self>) -> Result<(Meeting, Option<String>), String> {
        self.0.finish(None).map(|m| (m, None)).map_err(|e| e.to_string())
    }
}

type Update = (Option<CallProvider>, bool);

#[derive(Default)]
struct Hints {
    start: Mutex<Vec<HintStart>>,
    updates: Mutex<Vec<Update>>,
}
struct Capsule(Arc<Hints>);
impl CallHint for Capsule {
    fn update(&self, call: Option<&DetectedCall>, meeting_active: bool) {
        self.0.updates.lock().unwrap().push((call.map(|c| c.provider), meeting_active));
    }
}
struct Launcher(Arc<Hints>);
impl MeetingLauncher for Launcher {
    fn start(&self, session: MeetingSession) -> Result<Box<dyn ActiveMeetingHandle>, String> {
        let id = session.meeting().id.clone();
        Ok(Box::new(Recording(session, id)))
    }
    fn call_hint(&self, start: HintStart, notice: HintNotice) -> Option<Box<dyn CallHint>> {
        assert!(!notice().is_empty(), "Hinweistext fehlt");
        self.0.start.lock().unwrap().push(start);
        Some(Box::new(Capsule(self.0.clone())))
    }
}

/// Meldet einen Call sofort, denselben aber nur einmal, bis `reset`
#[derive(Default)]
struct Detector(Option<CallProvider>);
impl CallDetector for Detector {
    type Window = CallProvider;
    fn detect(windows: &[CallProvider]) -> Option<DetectedCall> {
        windows.first().map(|p| DetectedCall { app_name: p.display_name().into(), window_title: "Call".into(), provider: *p, process_path: String::new() })
    }
    fn poll(&mut self, windows: &[CallProvider]) -> Option<DetectedCall> {
        let call = Self::detect(windows)?;
        (self.0.replace(call.provider) != Some(call.provider)).then_some(call)
    }
    fn reset(&mut self) {
        self.0 = None;
    }
}

#[test]
fn the_native_call_hint_follows_the_model_across_random_runs() {
    for seed in 1..=60u64 {
        let home = tempfile::tempdir().unwrap();
        let hints = Arc::new(Hints::default());
        let meetings = MeetingsExtension::new(home.path(), Arc::new(Launcher(hints.clone())));
        let mut detector = Detector::default();
        // Modell
        let (mut announced, mut shown, mut recording, mut spawned) = (None, None, false, false);
        let mut rng = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15);
        for step in 0..40 {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            let at = format!("Seed {seed}, Schritt {step}");
            match rng % 8 {
                0 => {
                    let body = json!({"privacy": "local", "mode": "text", "consent": {"confirmed": true, "by": "verbal"}});
                    assert_eq!(meetings.handle("POST", "/api/meetings/start", &body).is_ok(), !recording, "{at}");
                    // Ein Start nimmt den Hinweis sofort weg, auch ohne weitere Abfrage
                    (recording, shown) = (true, None);
                }
                1 => {
                    assert_eq!(meetings.handle("POST", "/api/meetings/stop", &Value::Null).is_ok(), recording, "{at}");
                    recording = false;
                }
                2 if spawned => {
                    let start = hints.start.lock().unwrap()[0].clone();
                    assert_eq!(start(ConsentChannel::Chat).is_ok(), !recording, "I4: {at}");
                    (recording, shown) = (true, None);
                }
                n => {
                    let windows: &[CallProvider] = [&[][..], &[CallProvider::Zoom], &[CallProvider::Teams]][(n % 3) as usize];
                    let before = hints.updates.lock().unwrap().len();
                    let got = meetings.poll_calls(&mut detector, windows).map(|c| c.provider);
                    if recording {
                        (announced, shown) = (None, None);
                        assert_eq!(detector.0, None, "I2 (Erkennung vergisst): {at}");
                    } else {
                        match windows.first() {
                            Some(&p) if announced != Some(p) => (announced, shown) = (Some(p), Some(p)),
                            Some(_) => {}
                            None => shown = None,
                        }
                        spawned |= shown.is_some();
                    }
                    assert_eq!(got, shown, "I2/I3 (Rückgabe): {at}");
                    let updates = hints.updates.lock().unwrap()[before..].to_vec();
                    let expected: &[Update] = if spawned { &[(shown, recording)] } else { &[] };
                    assert_eq!(updates, expected, "I2/I3 (Kapsel): {at}");
                }
            }
            assert_eq!(hints.start.lock().unwrap().len(), usize::from(spawned), "I1: {at}");
        }
    }
}
