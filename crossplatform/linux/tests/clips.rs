//! Videos und App-Shots unter Linux über den echten Weg: App-Server → `LinuxClips` → `LinuxClipRuntime`. Ersetzt sind der
//! Desktop (Antworten aus dem Speicher), der Bildschirm-Rekorder und das Mikrofon (Skripte als echte Kindprozesse) und das
//! Sprachmodell. Der letzte Test nimmt mit echtem `ffmpeg` einen leeren Xvfb-Bildschirm auf, wo beides installiert ist.

mod support;

use serde_json::{json, Value};
use std::{
    fs,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst},
        mpsc, Arc, Mutex,
    },
    time::Duration,
};
use support::{eventually, http, Relay};
use tell_core::{
    asr::{AsrEngine, AsrError, SharedEngine},
    platform::{mic::CaptureCommand, runner::Call, Chord, CmdOutput, CommandRunner, ScriptedRunner, SystemRunner},
};
use tell_desktop::{
    clip_share::{tests_support::tiny_mp4, HttpBody, HttpRequest, HttpTransport},
    clips::{encode_png, ClipPrivacy, ClipStore, StudioStyle, SEAL_FILE},
    extensions::{ClipRuntime, ShotTarget},
    server::{App, Extensions, Platform, RpcError},
};
use tell_linux::{
    clip_http::CurlClipTransport,
    clips::{LinuxClipRuntime, LinuxClips},
    linux_capture::Audio,
    meetings::Recognition,
};

struct NoPlatform;
impl Platform for NoPlatform {}

fn png() -> Vec<u8> {
    encode_png(2, 1, &[1, 2, 3, 255, 4, 5, 6, 255]).unwrap()
}

fn alive(pid: u32) -> bool {
    fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|s| !s.rsplit_once(") ").unwrap().1.starts_with(['Z', 'X']))
}

// MARK: Desktop aus dem Speicher

#[derive(Clone)]
struct Desktop {
    kind: &'static str,
    app: Arc<Mutex<Option<String>>>,
    /// Kennungen des vorderen Fensters der Reihe nach, die letzte bleibt
    windows: Arc<Mutex<Vec<u32>>>,
    locked: Arc<AtomicBool>,
    /// Programme, die scheitern
    broken: Arc<Mutex<Vec<&'static str>>>,
    region: Arc<Mutex<Option<&'static str>>>,
    /// Der Rekorder hat seine Datei nicht selbst geschlossen: Die Länge steht nicht im Kopf, nur an den Bildern
    torn: Arc<AtomicBool>,
}

impl Desktop {
    fn new(kind: &'static str) -> Self {
        Self {
            kind,
            app: Arc::new(Mutex::new(Some("code".into()))),
            windows: Arc::new(Mutex::new(vec![77])),
            locked: Arc::default(),
            broken: Arc::default(),
            region: Arc::new(Mutex::new(Some("10 20 301 200"))),
            torn: Arc::default(),
        }
    }
    fn answer(&self, c: &Call) -> CmdOutput {
        let args: Vec<&str> = c.args.iter().map(String::as_str).collect();
        if self.broken.lock().unwrap().contains(&c.program.as_str()) {
            return CmdOutput::fail(1, "synthetischer Fehler\n");
        }
        let front = || {
            let mut w = self.windows.lock().unwrap();
            if w.len() > 1 { w.remove(0) } else { w[0] }
        };
        let app = || self.app.lock().unwrap().clone();
        let image = || CmdOutput { status: 0, stdout: png(), stderr: vec![] };
        match (c.program.as_str(), &args[..]) {
            ("hyprctl", ["activewindow", "-j"]) => CmdOutput::ok(&json!({"address": format!("0x{:x}", front()), "class": app(), "title": "Editor", "at": [5, 6], "size": [801, 600]}).to_string()),
            ("hyprctl", ["locked", "-j"]) => CmdOutput::ok(&json!({"locked": self.locked.load(SeqCst)}).to_string()),
            ("hyprctl", ["monitors", "-j"]) => CmdOutput::ok(r#"[{"name":"HDMI-A-1","focused":false},{"name":"DP-2","focused":true}]"#),
            ("swaymsg", ["-t", "get_tree", "-r"]) => CmdOutput::ok(&json!({"id": 1, "nodes": [{"id": 2, "nodes": [], "floating_nodes": [{"id": front(), "focused": true, "app_id": app(), "name": "Editor", "rect": {"x": 5, "y": 6, "width": 801, "height": 600}}]}]}).to_string()),
            ("swaymsg", ["-t", "get_outputs", "-r"]) => CmdOutput::ok(r#"[{"name":"eDP-1","focused":true}]"#),
            ("loginctl", _) => CmdOutput::ok(if self.locked.load(SeqCst) { "yes\n" } else { "no\n" }),
            ("xdotool", ["getactivewindow"]) => CmdOutput::ok(&format!("{}\n", front())),
            ("xdotool", ["getwindowname", _]) => CmdOutput::ok("Editor\n"),
            ("xdotool", ["getwindowgeometry", "--shell", id]) => CmdOutput::ok(&format!("WINDOW={id}\nX=-5\nY=6\nWIDTH=801\nHEIGHT=600\nSCREEN=0\n")),
            ("xdotool", ["getdisplaygeometry"]) => CmdOutput::ok("1920 1080\n"),
            ("grim" | "import" | "scrot", _) => image(),
            ("slurp" | "slop", _) => self.region.lock().unwrap().map_or(CmdOutput::fail(1, "selection cancelled"), CmdOutput::ok),
            ("ffprobe", [.., "packet=pts_time", _, _, _]) => CmdOutput::ok("0.466667\n"),
            ("ffprobe", [.., to]) if self.torn.load(SeqCst) && to.ends_with("screen.mkv") => CmdOutput::ok(&json!({"streams": [{"codec_type": "video", "width": 640, "height": 360}], "format": {}}).to_string()),
            ("ffprobe", _) => CmdOutput::ok(&json!({"streams": [{"codec_type": "video", "width": 640, "height": 360}, {"codec_type": "audio"}], "format": {"duration": "0.500000"}}).to_string()),
            ("ffmpeg", [.., "-"]) => image(),
            ("ffmpeg", [.., to]) => {
                fs::write(to, tiny_mp4()).unwrap();
                CmdOutput::ok("")
            }
            ("pw-record", ["--help"]) => CmdOutput::ok("--raw"),
            ("wl-copy" | "xclip", _) => CmdOutput::ok(""),
            other => CmdOutput::fail(1, &format!("unerwartet: {other:?}")),
        }
    }
}

struct Listener;
impl AsrEngine for Listener {
    fn name(&self) -> String {
        "test".into()
    }
    fn transcribe(&self, pcm: &[f32], _: u32) -> Result<String, AsrError> {
        Ok(if pcm.iter().any(|s| *s != 0.) { "Hier sieht man den neuen Header.".into() } else { String::new() })
    }
}

/// Fragt beim Laden, ob das Mikrofon schon zu ist
struct Model(Option<String>);
impl Recognition for Model {
    fn missing(&self) -> Option<String> {
        self.0.clone()
    }
    fn load(&self) -> Result<SharedEngine, String> {
        self.0.clone().map_or_else(|| Ok(Arc::new(Listener) as SharedEngine), Err)
    }
}

/// Lädt erst, wenn der Test es erlaubt. Solange hängt der Abschluss beim Transkript.
struct SlowModel(Mutex<mpsc::Receiver<()>>);
impl Recognition for SlowModel {
    fn missing(&self) -> Option<String> {
        None
    }
    fn load(&self) -> Result<SharedEngine, String> {
        self.0.lock().unwrap().recv_timeout(Duration::from_secs(30)).map_err(|e| e.to_string())?;
        Ok(Arc::new(Listener))
    }
}

/// `ffmpeg` und `ffprobe` echt, alles andere aus dem Speicher
struct RealFfmpeg(Arc<ScriptedRunner>);
impl CommandRunner for RealFfmpeg {
    fn run(&self, program: &str, args: &[&str], o: &tell_core::platform::RunOptions) -> std::io::Result<CmdOutput> {
        if program.starts_with("ff") { SystemRunner.run(program, args, o) } else { self.0.run(program, args, o) }
    }
    fn exists(&self, program: &str) -> bool {
        program.starts_with("ff") || self.0.exists(program)
    }
}

/// Hält beim Zusammenfügen an: meldet sich und wartet auf das Zeichen
struct Halted(Arc<ScriptedRunner>, Mutex<(mpsc::Sender<()>, mpsc::Receiver<()>)>);
impl CommandRunner for Halted {
    fn run(&self, program: &str, args: &[&str], o: &tell_core::platform::RunOptions) -> std::io::Result<CmdOutput> {
        if program == "ffmpeg" && args.last().is_some_and(|to| to.ends_with("mux.mp4")) {
            let (reached, go) = &*self.1.lock().unwrap();
            reached.send(()).unwrap();
            go.recv_timeout(Duration::from_secs(30)).unwrap();
        }
        self.0.run(program, args, o)
    }
    fn exists(&self, program: &str) -> bool {
        self.0.exists(program)
    }
}

struct World {
    dir: tempfile::TempDir,
    desktop: Desktop,
    runner: Arc<ScriptedRunner>,
    runtime: LinuxClipRuntime,
    app: App,
}

const X11: &[&str] = &["xdotool", "import", "scrot", "ffmpeg", "ffprobe", "slop", "xclip", "pw-record"];
const HYPR: &[&str] = &["hyprctl", "grim", "slurp", "wf-recorder", "ffmpeg", "ffprobe", "wl-copy", "pw-record"];
const SWAY: &[&str] = &["swaymsg", "grim", "slurp", "wf-recorder", "ffmpeg", "ffprobe", "wl-copy", "pw-record"];

impl World {
    fn new(kind: &'static str, tools: &[&str]) -> Self {
        Self::with(kind, tools, None, |r| r)
    }
    fn with(kind: &'static str, tools: &[&str], no_model: Option<&str>, shape: impl FnOnce(ScriptedRunner) -> ScriptedRunner) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let desktop = Desktop::new(kind);
        let d = desktop.clone();
        let runner = Arc::new(shape(ScriptedRunner::new(tools, move |c| Ok(d.answer(c)))));
        let env = move |k: &str| {
            let on = match (kind, k) {
                ("x11", "DISPLAY") => ":7",
                ("hypr", "HYPRLAND_INSTANCE_SIGNATURE") => "x",
                ("hypr" | "sway" | "gnome", "WAYLAND_DISPLAY") => "wayland-1",
                _ => return None,
            };
            Some(on.to_string())
        };
        // Beide schreiben ihre Nummer und die eines stillen Enkels auf, wie ein Startskript ohne `exec`
        let pids = dir.path().join("pids");
        let mic = {
            let pids = pids.clone();
            move |_: &CaptureCommand| {
                let mut c = Command::new("sh");
                c.args(["-c", r#"while :; do printf '\001\020\001\020\001\020\001\020'; sleep 0.01; done & echo "mic $$ $!" >> "$1"; wait"#, "_"]).arg(&pids);
                c
            }
        };
        let audio = Audio { runner: runner.clone(), launch: Arc::new(mic) };
        let mut runtime = LinuxClipRuntime::new(&dir.path().join("tell"), audio, env, Arc::new(Model(no_model.map(str::to_string))));
        runtime.launch = Arc::new(move |program, args| {
            let to = args.last().unwrap();
            let mut c = Command::new("sh");
            c.args(["-c", r#"echo "$1" > "$2"; echo "screen $$ $$" >> "$3"; trap 'echo ende >> "$2"; exit 0' TERM; while :; do sleep 0.02; done"#, "_", program, to]).arg(&pids);
            c
        });
        let asked = desktop.app.clone();
        if kind == "x11" {
            // Auf X11 fragt das Produkt den X-Server selbst, nicht über ein Programm
            runtime.front_app = Arc::new(move || asked.lock().unwrap().clone());
        }
        let app = Self::app(&runtime);
        Self { dir, desktop, runner, runtime, app }
    }
    fn app(runtime: &LinuxClipRuntime) -> App {
        // Wie ein neuer Prozess: eigene Kenntnis der laufenden Aufnahme
        let env = runtime.env.clone();
        let mut fresh = LinuxClipRuntime::new(&runtime.home, runtime.audio.clone(), move |k| env(k), runtime.recognition.clone());
        (fresh.launch, fresh.front_app, fresh.transport) = (runtime.launch.clone(), runtime.front_app.clone(), runtime.transport.clone());
        App::new(&runtime.home, Arc::new(NoPlatform), Extensions { clips: Some(Arc::new(LinuxClips::new(fresh))), ..Extensions::default() })
    }
    fn call(&self, method: &str, path: &str, body: Value) -> Result<Value, (u16, String)> {
        self.app.route(method, path, &body).map_err(|RpcError(code, m)| (code, m))
    }
    fn store(&self) -> ClipStore {
        ClipStore::new(&self.runtime.home)
    }
    fn clips(&self) -> PathBuf {
        self.runtime.home.join("data/clips")
    }
    /// (Art, Prozess, Enkel)
    fn pids(&self) -> Vec<(String, u32, u32)> {
        let text = fs::read_to_string(self.dir.path().join("pids")).unwrap_or_default();
        let parse = |l: &str| {
            let mut w = l.split(' ');
            (w.next().unwrap().to_string(), w.next().unwrap().parse().unwrap(), w.next().unwrap().parse().unwrap())
        };
        text.lines().map(parse).collect()
    }
    fn running(&self, kind: &str) -> usize {
        self.pids().iter().filter(|(k, a, b)| k == kind && (alive(*a) || alive(*b))).count()
    }
    fn start(&self, body: Value) -> String {
        let r = self.call("POST", "/api/clips/record/start", body).unwrap();
        r["recording"]["id"].as_str().unwrap().to_string()
    }
    fn voice(&self, id: &str) -> PathBuf {
        self.clips().join(id).join(".partial/audio.wav")
    }
    /// Der Befehl, der zuletzt Bild und Ton zusammengefügt hat
    fn mux(&self) -> String {
        self.runner.lines().into_iter().rfind(|l| l.starts_with("ffmpeg") && l.ends_with("mux.mp4")).unwrap()
    }
    fn wait_for_voice(&self, id: &str) {
        // Über 1 s Ton heißt: auch der Kopf ist schon einmal gesichert
        eventually("Ton liegt live auf der Platte", || tell_core::wav::read_info(&self.voice(id)).is_ok_and(|i| i.is_some_and(|i| i.declared_data_bytes > 32)));
    }
}

fn files(dir: &Path) -> Vec<PathBuf> {
    fs::read_dir(dir).into_iter().flatten().flatten().flat_map(|e| if e.path().is_dir() { files(&e.path()) } else { vec![e.path()] }).collect()
}

// MARK: Datenschutz-Tor und Fotos

#[test]
fn no_photo_when_locked_unknown_excluded_or_when_the_window_changes() {
    for (kind, tools) in [("hypr", HYPR), ("sway", SWAY), ("x11", X11)] {
        let w = World::new(kind, tools);
        let took = || w.runner.calls().iter().any(|c| matches!(c.program.as_str(), "grim" | "import" | "scrot" | "ffmpeg"));
        let refused = |what: &str, mode: &str| {
            let (code, text) = w.call("POST", "/api/clips/capture", json!({"mode": mode})).expect_err(what);
            assert_eq!(code, 403, "{kind} {what}: {text}");
            assert!(files(&w.clips()).is_empty(), "{kind} {what}: etwas liegt auf der Platte");
        };
        w.desktop.locked.store(true, SeqCst);
        refused("gesperrter Bildschirm", "screen");
        w.desktop.locked.store(false, SeqCst);
        *w.desktop.app.lock().unwrap() = None;
        refused("unbekannte App", "screen");
        for app in ["pinentry", "pinentry-gnome3", "gcr-prompter", "polkit-gnome-authentication-agent-1", "org.kde.ksshaskpass", "hyprlock", "swaylock", "org.keepassxc.KeePassXC", "Proton-Pass", "com.bitwarden.desktop"] {
            *w.desktop.app.lock().unwrap() = Some(app.into());
            refused(app, "window");
            refused(app, "screen");
        }
        assert!(!took(), "{kind}: Foto trotz Sperre: {:?}", w.runner.lines());
        // Zwischen Auswahl und Prüfung kommt ein anderes Fenster nach vorn
        *w.desktop.app.lock().unwrap() = Some("code".into());
        *w.desktop.windows.lock().unwrap() = vec![77, 78];
        refused("Fensterwechsel vorher", "window");
        // … erst nach dem Foto: das Bild fällt weg. Vorher fragen Ziel, Prüfung (zweimal) und Foto, unter Wayland auch die App-Abfrage.
        *w.desktop.windows.lock().unwrap() = [vec![77; if kind == "x11" { 4 } else { 5 }], vec![78]].concat();
        refused("Fensterwechsel danach", "window");
        assert!(took());
        *w.desktop.windows.lock().unwrap() = vec![77];
        let shot = w.call("POST", "/api/clips/capture", json!({"mode": "window", "note": "synthetisch"})).unwrap();
        assert_eq!((shot["item"]["title"].as_str(), shot["item"]["kind"].as_str()), (Some("Editor"), Some("shot")), "{kind}");
        assert_eq!(w.store().list().unwrap().len(), 1);
    }
}

#[test]
fn photos_name_the_exact_target_and_fall_back_to_the_next_tool() {
    let shoot = |w: &World, mode: &str| {
        let before = w.runner.calls().len();
        w.call("POST", "/api/clips/capture", json!({"mode": mode})).unwrap_or_else(|e| panic!("{} {mode}: {e:?}", w.desktop.kind));
        w.runner.calls()[before..].iter().filter(|c| matches!(c.program.as_str(), "grim" | "import" | "scrot" | "ffmpeg")).map(Call::line).collect::<Vec<_>>()
    };
    let w = World::new("hypr", HYPR);
    assert_eq!(shoot(&w, "screen"), ["grim -o DP-2 -"]);
    assert_eq!(shoot(&w, "window"), ["grim -g 5,6 801x600 -"]);
    assert_eq!(shoot(&w, "region"), ["grim -g 10,20 301x200 -"]);
    let w = World::new("sway", SWAY);
    assert_eq!(shoot(&w, "screen"), ["grim -o eDP-1 -"]);
    assert_eq!(shoot(&w, "window"), ["grim -g 5,6 801x600 -"]);
    let w = World::new("x11", X11);
    assert_eq!(shoot(&w, "screen"), ["import -silent -window root png:-"]);
    assert_eq!(shoot(&w, "window"), ["import -silent -window 77 png:-"]);
    assert_eq!(shoot(&w, "region"), ["import -silent -window root -crop 301x200+10+20 +repage png:-"]);
    w.desktop.broken.lock().unwrap().extend(["import", "scrot"]);
    let lines = shoot(&w, "window");
    // Das Fenster ragt links hinaus: `ffmpeg` bekommt nur den sichtbaren Teil
    assert!(lines.len() == 3 && lines[2].contains("-video_size 796x600 -i :7+0,6"), "{lines:?}");
}

#[test]
fn a_missing_tool_is_named_and_never_reads_as_cancelled() {
    let say = |kind, tools: &[&str], path: &str, mode: &str| {
        let w = World::new(kind, tools);
        let (_, text) = w.call("POST", path, json!({"mode": mode})).expect_err(mode);
        assert!(files(&w.clips()).is_empty(), "{text}: etwas blieb liegen");
        assert_eq!((w.running("mic"), w.running("screen")), (0, 0));
        text
    };
    let (shot, video) = ("/api/clips/capture", "/api/clips/record/start");
    for (kind, tools, path, mode, want) in [
        ("hypr", &["hyprctl"][..], shot, "screen", "`grim`"),
        ("hypr", &["hyprctl", "grim"], shot, "region", "`slurp`"),
        ("hypr", &["hyprctl", "ffmpeg"], video, "screen", "`wf-recorder`"),
        ("sway", &["swaymsg", "wf-recorder"], video, "screen", "`ffmpeg`"),
        ("sway", &["swaymsg", "wf-recorder", "ffmpeg"], video, "region", "`slurp`"),
        ("x11", &["xdotool"], shot, "screen", "`import`"),
        ("x11", &["import"], shot, "window", "`xdotool`"),
        ("x11", &["import"], shot, "region", "`slop`"),
        ("x11", &["xdotool"], video, "screen", "`ffmpeg`"),
        ("x11", &["xdotool", "ffmpeg"], video, "screen", "`ffprobe`"),
        ("sway", &["swaymsg", "wf-recorder", "ffmpeg"], video, "screen", "`ffprobe`"),
        ("gnome", &["ffmpeg", "grim", "wf-recorder"], shot, "screen", "GNOME und KDE"),
        ("gnome", &["ffmpeg", "grim", "wf-recorder"], video, "screen", "GNOME und KDE"),
    ] {
        let text = say(kind, tools, path, mode);
        assert!(text.contains(want) && !text.contains("gewählt"), "{kind} {path} {mode}: {text}");
    }
    let w = World::new("x11", X11);
    *w.desktop.region.lock().unwrap() = None;
    assert_eq!(w.call("POST", video, json!({"mode": "region"})).unwrap_err(), (409, "Kein Bereich gewählt. Nichts aufgenommen.".into()));
    *w.desktop.region.lock().unwrap() = Some("1 2 3 4");
    assert!(w.call("POST", video, json!({"mode": "region"})).unwrap_err().1.contains("zu klein"));
}

#[test]
fn the_video_key_follows_linux_chords() {
    let w = World::new("x11", X11);
    for (chord, ok) in [("ctrl+shift+f9", true), ("super+r", true), ("alt+1", true), ("f9", false), ("ctrl", false), ("ctrl+shift", false)] {
        assert_eq!(w.runtime.video_key_ok(&Chord::parse(chord).unwrap()), ok, "{chord}");
        assert_eq!(w.call("POST", "/api/clips/settings", json!({"videoKey": chord})).is_ok(), ok, "{chord}");
    }
}

#[test]
fn copying_offers_image_and_text_or_falls_back_to_text() {
    let shot = |w: &World| {
        let id = w.store().create_shot("Editor".into(), "Notiz".into(), 1., &png()).unwrap().id;
        w.call("POST", &format!("/api/clips/{id}/copy"), Value::Null)
    };
    // Mehrere Formate zugleich
    let got = Arc::new(Mutex::new(vec![]));
    let seen = got.clone();
    let w = World::with("sway", SWAY, None, move |r| {
        r.with_formats(move |formats, expect| {
            assert!(expect.is_none());
            *seen.lock().unwrap() = formats.to_vec();
            Ok(true)
        })
    });
    shot(&w).unwrap();
    let formats = got.lock().unwrap().clone();
    assert_eq!(formats.iter().map(|f| f.0.as_str()).collect::<Vec<_>>(), ["image/png", "text/plain;charset=utf-8", "text/plain"]);
    assert!(formats[0].1 == png() && String::from_utf8_lossy(&formats[1].1).contains("Notiz"));
    // Nur eines: das Bild
    let w = World::new("x11", X11);
    shot(&w).unwrap();
    let copies = |w: &World| w.runner.calls().into_iter().filter(|c| matches!(c.program.as_str(), "xclip" | "wl-copy")).collect::<Vec<_>>();
    assert_eq!(copies(&w).iter().map(Call::line).collect::<Vec<_>>(), ["xclip -selection clipboard -i -t image/png"]);
    assert!(!copies(&w)[0].capture, "xclip hält eine mitgelesene Ausgabe offen");
    // Das Bild geht nicht: der Text kommt an
    let failing = Arc::new(AtomicUsize::new(0));
    let (w, count) = (World::new("sway", SWAY), failing.clone());
    let runner = Arc::new(ScriptedRunner::new(&["wl-copy"], move |c| {
        let image = c.args.iter().any(|a| a == "image/png");
        count.fetch_add(1, SeqCst);
        Ok(if image { CmdOutput::fail(1, "") } else { CmdOutput::ok("") })
    }));
    let mut runtime = w.runtime.clone();
    runtime.audio.runner = runner.clone();
    let id = w.store().create_shot("Editor".into(), "Notiz".into(), 1., &png()).unwrap().id;
    runtime.copy_clip("Notiz", &w.store().image(&id).unwrap()).unwrap();
    assert_eq!(failing.load(SeqCst), 2);
    assert_eq!(runner.calls()[1].stdin.as_deref(), Some("Notiz"));
    // Nichts installiert
    assert!(shot(&World::new("x11", &["xdotool"])).unwrap_err().1.contains("`xclip`"));
}

// MARK: Aufnahme

#[test]
fn a_recording_keeps_the_voice_live_closes_everything_and_becomes_a_clip() {
    for (kind, tools) in [("x11", X11), ("hypr", HYPR)] {
        let w = World::new(kind, tools);
        let id = w.start(json!({"title": "Demo", "privacy": "local", "camera": true}));
        w.wait_for_voice(&id);
        eventually("beide laufen", || (w.running("mic"), w.running("screen")) == (1, 1));
        let st = w.call("GET", "/api/clips/record/status", Value::Null).unwrap();
        assert!(st["recording"]["mic"] == true && st["recording"]["micLevel"].as_f64().unwrap() > 0., "{st}");
        assert!(st["recording"]["warning"].as_str().unwrap().contains("Kamera"), "{st}");
        // Das Rohbild heißt nicht `video.mp4`: das hielte der Neustart für fertig und löschte den Ton
        let partial = w.clips().join(&id).join(".partial");
        assert!(partial.join("screen.mkv").is_file() && !partial.join("video.mp4").exists());
        assert!(w.clips().join(&id).join(SEAL_FILE).is_file(), "Sperrmarke fehlt während der Aufnahme");
        let done = w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
        assert_eq!((w.running("mic"), w.running("screen")), (0, 0), "{kind}: etwas läuft noch");
        let item = &done["item"];
        assert_eq!((item["id"].as_str(), item["kind"].as_str(), item["title"].as_str()), (Some(id.as_str()), Some("video"), Some("Demo")));
        assert_eq!((item["privacy"].as_str(), item["studioStyle"].as_str(), item["width"].as_u64()), (Some("local"), Some("original"), Some(640)));
        assert_eq!(item["transcript"], "Hier sieht man den neuen Header.");
        let dir = w.clips().join(&id);
        assert!(!partial.exists() && dir.join("video.mp4").is_file() && dir.join("thumb.png").is_file());
        let mux = w.mux();
        for part in ["-map 0:v:0 -map 1:a:0", "-c:a aac", "-c:v copy", "-movflags +faststart"] {
            assert!(mux.contains(part), "{part} fehlt: {mux}");
        }
        // Lokal bleibt lokal
        assert_eq!(w.call("POST", &format!("/api/clips/{id}/share"), Value::Null).unwrap_err().0, 403);
    }
}

#[test]
fn cancel_deletes_everything_and_a_dead_recorder_never_starts_a_recording() {
    let w = World::new("x11", X11);
    let id = w.start(json!({}));
    w.call("POST", "/api/clips/record/cancel", Value::Null).unwrap();
    assert_eq!((w.running("mic"), w.running("screen")), (0, 0));
    assert!(!w.clips().join(id).exists());
    let mut w = World::new("x11", X11);
    w.runtime.launch = Arc::new(|_, _| {
        let mut c = Command::new("sh");
        c.args(["-c", "echo 'Cannot open display :7' >&2; exit 1"]);
        c
    });
    w.app = World::app(&w.runtime);
    let (code, text) = w.call("POST", "/api/clips/record/start", json!({})).unwrap_err();
    assert!(code == 503 && text.contains("Cannot open display"), "{code} {text}");
    assert_eq!(w.running("mic"), 0);
    assert!(files(&w.clips()).is_empty());
    w.desktop.locked.store(true, SeqCst);
    assert!(w.call("POST", "/api/clips/record/start", json!({})).unwrap_err().1.contains("gesperrt"));
    w.desktop.locked.store(false, SeqCst);
    *w.desktop.app.lock().unwrap() = Some("keepassxc".into());
    assert!(w.call("POST", "/api/clips/record/start", json!({"mode": "window"})).unwrap_err().1.contains("gesperrt"), "Fenster einer gesperrten App");
}

/// Ein Rekorder, der nicht hören will, hält weder den Stopp auf noch bleibt er zurück
#[test]
fn a_hanging_recorder_is_killed_and_the_voice_survives() {
    let mut w = World::new("x11", X11);
    let pids = w.dir.path().join("pids");
    w.runtime.launch = Arc::new(move |_, args| {
        let mut c = Command::new("sh");
        c.args(["-c", r#"trap '' TERM; echo bild > "$1"; echo "screen $$ $$" >> "$2"; while :; do sleep 0.05; done"#, "_", args.last().unwrap()]).arg(&pids);
        c
    });
    w.app = World::app(&w.runtime);
    w.desktop.torn.store(true, SeqCst);
    let id = w.start(json!({}));
    w.wait_for_voice(&id);
    let begun = std::time::Instant::now();
    let done = w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    assert!(begun.elapsed() < Duration::from_secs(20), "{:?}", begun.elapsed());
    assert_eq!((w.running("screen"), w.running("mic")), (0, 0));
    assert_eq!(done["item"]["transcript"], "Hier sieht man den neuen Header.");
    // Dem Bild fehlt das Ende, nicht der Anfang: Der Unterschied zum Ton ist kein Vorsprung
    assert!(!w.mux().contains("-ss"), "Anfang der Stimme abgeschnitten: {}", w.mux());
}

/// `ffmpeg` bricht beim zweiten `SIGTERM` sofort ab, statt seine Datei zu schließen. Dann fehlt das Ende des Bildes.
#[test]
fn the_recorder_is_asked_to_stop_exactly_once() {
    let mut w = World::new("x11", X11);
    let asked = w.dir.path().join("asked");
    let log = asked.clone();
    w.runtime.launch = Arc::new(move |_, args| {
        let mut c = Command::new("sh");
        // Ohne `sleep`, damit zwei Signale kurz nacheinander nicht zu einem werden
        c.args(["-c", r#"trap 'echo bitte >> "$2"' TERM; echo bild > "$1"; until [ -s "$2" ]; do :; done; i=0; while [ $i -lt 200000 ]; do i=$((i+1)); done"#, "_", args.last().unwrap()]).arg(&log);
        c
    });
    w.app = World::app(&w.runtime);
    w.start(json!({"mic": false}));
    w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    assert_eq!(fs::read_to_string(asked).unwrap(), "bitte\n");
}

#[test]
fn without_model_or_microphone_the_video_is_saved_and_says_what_is_missing() {
    let w = World::with("x11", X11, Some("Das Sprachmodell fehlt."), |r| r);
    let id = w.start(json!({}));
    w.wait_for_voice(&id);
    let done = w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    assert!(done["warning"].as_str().unwrap().contains("Sprachmodell fehlt") && done["item"]["transcript"] == "", "{done}");
    let no_mic: Vec<&str> = X11.iter().copied().filter(|t| *t != "pw-record").collect();
    let w = World::new("x11", &no_mic);
    let id = w.start(json!({}));
    let done = w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    assert!(done["warning"].as_str().unwrap().contains("Ohne Mikrofon") && w.store().get(&id).is_ok(), "{done}");
    // Ohne Mikrofon gewollt: keine Warnung, kein Mikrofon
    let w = World::new("x11", X11);
    w.start(json!({"mic": false}));
    let done = w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    assert!(done["warning"].is_null() && w.pids().iter().all(|p| p.0 != "mic"), "{done}");
}

#[test]
fn a_failed_mux_keeps_the_voice_and_the_next_start_rescues_it() {
    let w = World::new("x11", X11);
    let id = w.start(json!({"title": "Zu retten", "privacy": "confidential"}));
    w.wait_for_voice(&id);
    w.desktop.broken.lock().unwrap().push("ffmpeg");
    let (_, text) = w.call("POST", "/api/clips/record/stop", Value::Null).unwrap_err();
    assert!(text.contains("bleibt gesichert"), "{text}");
    let listed = w.call("GET", "/api/clips", Value::Null).unwrap();
    assert!(listed["recoverable"][0]["id"] == id.as_str() && listed["recoverable"][0]["audioSec"].as_f64().unwrap() > 0., "{listed}");
    // Immer noch kaputt: nichts geht verloren, der Start klappt
    World::app(&w.runtime);
    assert!(w.voice(&id).is_file());
    w.desktop.broken.lock().unwrap().clear();
    let next = World::app(&w.runtime);
    let listed = next.route("GET", "/api/clips", &Value::Null).unwrap();
    assert_eq!((listed["items"][0]["title"].as_str(), listed["items"][0]["privacy"].as_str()), (Some("Zu retten"), Some("confidential")), "{listed}");
    assert!(!w.mux().contains("-ss"), "Anfang der Stimme abgeschnitten: {}", w.mux());
    assert!(listed["recoverable"].as_array().unwrap().is_empty() && !w.voice(&id).exists());
}

#[test]
fn a_second_window_cannot_touch_or_double_a_running_recording() {
    let w = World::new("x11", X11);
    let id = w.start(json!({}));
    w.wait_for_voice(&id);
    let second = World::app(&w.runtime);
    let listed = second.route("GET", "/api/clips", &Value::Null).unwrap();
    assert!(listed["recoverable"].as_array().unwrap().is_empty(), "{listed}");
    assert_eq!(second.route("DELETE", &format!("/api/clips/{id}"), &Value::Null).unwrap_err().0, 409);
    assert!(second.route("POST", "/api/clips/record/start", &json!({})).unwrap_err().1.contains("anderen Tell-Fenster"));
    assert_eq!(w.running("mic"), 1);
    w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    // Danach darf das zweite Fenster aufnehmen und löschen
    second.route("DELETE", &format!("/api/clips/{id}"), &Value::Null).unwrap();
    second.route("POST", "/api/clips/record/start", &json!({})).unwrap();
    second.route("POST", "/api/clips/record/cancel", &Value::Null).unwrap();
}

/// Während „Stopp“ noch zusammenfügt und transkribiert, ist die Aufnahme weder unterbrochen noch löschbar, in keinem Fenster
#[test]
fn a_recording_being_saved_is_neither_offered_as_interrupted_nor_deletable() {
    let mut w = World::new("x11", X11);
    let (go, wait) = mpsc::channel();
    w.runtime.recognition = Arc::new(SlowModel(Mutex::new(wait)));
    w.app = World::app(&w.runtime);
    let second = World::app(&w.runtime);
    let id = w.start(json!({}));
    w.wait_for_voice(&id);
    let done = std::thread::scope(|s| {
        let stop = s.spawn(|| w.call("POST", "/api/clips/record/stop", Value::Null));
        let muxed = w.clips().join(&id).join(".partial/mux.mp4");
        eventually("zusammengefügt, Transkript steht aus", || muxed.is_file() && w.running("mic") == 0);
        for (app, window) in [(&w.app, "eigenes Fenster"), (&second, "zweites Fenster")] {
            let listed = app.route("GET", "/api/clips", &Value::Null).unwrap();
            let deleted = app.route("DELETE", &format!("/api/clips/{id}"), &Value::Null).map_err(|e| e.0);
            assert_eq!((&listed["recoverable"], deleted, w.voice(&id).is_file()), (&json!([]), Err(409), true), "{window}: Liste, Löschen, Ton noch da");
        }
        go.send(()).unwrap();
        stop.join().unwrap().unwrap()
    });
    assert_eq!(done["item"]["transcript"], "Hier sieht man den neuen Header.");
    assert_eq!(w.call("GET", "/api/clips", Value::Null).unwrap()["items"][0]["id"], id.as_str());
    w.call("DELETE", &format!("/api/clips/{id}"), Value::Null).unwrap();
}

/// Ein drittes Fenster rettet beim Start, während das zweite noch nach „Verwerfen“ fragt: Das gerettete Video bleibt.
#[test]
fn discarding_in_one_window_never_deletes_what_another_window_rescues() {
    let w = World::new("x11", X11);
    let second = World::app(&w.runtime);
    let list = || second.route("GET", "/api/clips", &Value::Null).unwrap();
    let discard = |id: &str| second.route("DELETE", &format!("/api/clips/{id}/partial"), &Value::Null).map_err(|e| e.0);
    let interrupted = |title: &str| {
        let p = w.store().begin_video(title.into(), String::new(), ClipPrivacy::Local, StudioStyle::Original, 1.).unwrap();
        fs::write(p.audio_path(), tell_core::wav::encode(&[9; 16_000], 16_000)).unwrap();
        p
    };
    // Nebenbei läuft eine andere Aufnahme. Ihre Kennung steht danach noch in der Sperrdatei.
    let other = interrupted("Nur Ton");
    let kept = || files(&other.dir).into_iter().map(|f| (fs::read(&f).unwrap(), f)).collect::<Vec<_>>();
    let before = kept();
    let running = w.start(json!({}));
    w.wait_for_voice(&running);
    assert_eq!(discard(&running), Err(409));
    let own = w.call("DELETE", &format!("/api/clips/{}/partial", other.clip.id), Value::Null).map_err(|e| e.0);
    assert_eq!((own, discard(&other.clip.id)), (Err(409), Err(409)), "fremde Kennung in der gehaltenen Sperre");
    assert!(!before.is_empty() && kept() == before && w.voice(&running).is_file());
    w.call("POST", "/api/clips/record/stop", Value::Null).unwrap();
    discard(&other.clip.id).unwrap();
    assert!(!w.clips().join(&other.clip.id).exists());

    let p = interrupted("Zu retten");
    fs::write(p.dir.join("screen.mkv"), b"bild").unwrap();
    let asked = list()["recoverable"][0]["id"].as_str().unwrap().to_string();
    let (reached, rescuing) = mpsc::channel();
    let (go, wait) = mpsc::channel();
    let mut third = w.runtime.clone();
    third.audio.runner = Arc::new(Halted(w.runner.clone(), Mutex::new((reached, wait))));
    std::thread::scope(|s| {
        let rescue = s.spawn(|| drop(World::app(&third)));
        rescuing.recv_timeout(Duration::from_secs(30)).unwrap();
        let (listed, discarded) = (list(), discard(&asked));
        go.send(()).unwrap();
        rescue.join().unwrap();
        assert_eq!((&listed["recoverable"], discarded), (&json!([]), Err(409)), "während der Rettung");
    });
    assert_eq!(discard(&asked), Err(409), "nach der Rettung");
    let listed = list();
    assert!(listed["items"].as_array().unwrap().iter().any(|c| c["id"] == asked.as_str()) && listed["recoverable"] == json!([]), "{listed}");
    assert_eq!(fs::read(w.store().video_path(&asked).unwrap()).unwrap(), tiny_mp4());
}

/// Lässt sich die Sperrdatei nicht öffnen, ist offen, ob jemand aufnimmt: Verwerfen löscht dann nichts
#[test]
fn discarding_without_a_usable_lock_deletes_nothing() {
    let w = World::new("x11", X11);
    let p = w.store().begin_video("Nur Ton".into(), String::new(), ClipPrivacy::Local, StudioStyle::Original, 1.).unwrap();
    let voice = tell_core::wav::encode(&[9; 16_000], 16_000);
    fs::write(p.audio_path(), &voice).unwrap();
    let discard = || w.call("DELETE", &format!("/api/clips/{}/partial", p.clip.id), Value::Null).map_err(|e| e.0);
    let lock = w.runtime.home.join("clip.lock");
    fs::remove_file(&lock).unwrap();
    fs::create_dir(&lock).unwrap();
    assert_eq!(discard(), Err(409));
    assert_eq!(fs::read(p.audio_path()).unwrap(), voice);
    fs::remove_dir(&lock).unwrap();
    discard().unwrap();
    assert!(!w.clips().join(&p.clip.id).exists());
}

/// Endet der Abschluss in einem anderen Fenster zwischen Liste und Sperrprüfung, gilt das Video nicht als unterbrochen
#[test]
fn a_video_saved_while_the_gallery_is_read_is_not_offered_as_interrupted() {
    let w = World::new("x11", X11);
    let p = w.store().begin_video("Fertig".into(), String::new(), ClipPrivacy::Local, StudioStyle::Original, 1.).unwrap();
    fs::write(p.video_path(), tiny_mp4()).unwrap();
    // Eine gesperrte FIFO als Sperrdatei hält die Prüfung an, bis der Test sie schließt
    let lock = w.runtime.home.join("clip.lock");
    let _ = fs::remove_file(&lock);
    assert!(Command::new("mkfifo").arg(&lock).status().unwrap().success());
    let mut held = fs::File::options().read(true).write(true).open(&lock).unwrap();
    held.write_all(b"eine andere Aufnahme").unwrap();
    held.try_lock().unwrap();
    let opened = || fs::read_dir("/proc/self/fd").unwrap().flatten().filter(|fd| fs::read_link(fd.path()).is_ok_and(|to| to == lock)).count();
    let listed = std::thread::scope(|s| {
        let list = s.spawn(|| w.call("GET", "/api/clips", Value::Null).unwrap());
        eventually("Sperre wird geprüft", || opened() == 2);
        w.store().finalize_video(&p, Default::default()).unwrap();
        drop(held);
        list.join().unwrap()
    });
    assert_eq!(listed["recoverable"], json!([]));
}

/// Die Binärdatei: `SIGKILL` mitten in der Aufnahme schließt Mikrofon und Rekorder, und der nächste Start macht daraus ein Video
#[test]
fn the_binary_leaves_no_microphone_open_after_sigkill_and_rescues_the_video() {
    use std::io::{BufRead, BufReader};
    let tmp = tempfile::tempdir().unwrap();
    let at = |name: &str| tmp.path().join(name);
    for dir in ["bin", "home", "tell", "run"] {
        fs::create_dir(at(dir)).unwrap();
    }
    fs::write(at("tiny.mp4"), tiny_mp4()).unwrap();
    let tool = |name: &str, script: &str| {
        fs::write(at("bin").join(name), format!("#!/bin/sh\n{script}\n")).unwrap();
        fs::set_permissions(at("bin").join(name), fs::Permissions::from_mode(0o755)).unwrap();
    };
    tool("pw-record", r#"[ "$1" = --help ] && { echo --raw; exit; }; while :; do printf '\001\020\001\020'; /bin/sleep 0.01; done & echo "$$ $!" >> "$PIDS"; wait"#);
    tool("hyprctl", r#"case "$1" in activewindow) echo '{"address":"0x1","class":"code","title":"Editor","at":[0,0],"size":[640,360]}';; locked) echo '{"locked":false}';; monitors) echo '[]';; esac"#);
    tool("wf-recorder", r#"for to; do :; done; echo bild > "$to"; echo "$$ $$" >> "$PIDS"; while :; do /bin/sleep 0.05; done"#);
    tool("ffprobe", r#"echo '{"streams":[{"codec_type":"video","width":640,"height":360},{"codec_type":"audio"}],"format":{"duration":"1.0"}}'"#);
    tool("ffmpeg", r#"for to; do :; done; [ "$to" = - ] && exit 1; /bin/cat "$TINY" > "$to""#);
    let ui = || {
        let mut c = Command::new(env!("CARGO_BIN_EXE_tell"));
        c.args(["ui", "--json", "--no-open", "--port", "0"]).env_clear().stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
        c.envs([("HOME", at("home")), ("TELL_HOME", at("tell")), ("XDG_RUNTIME_DIR", at("run")), ("PATH", at("bin")), ("PIDS", at("pids")), ("TINY", at("tiny.mp4"))]);
        c.env("HYPRLAND_INSTANCE_SIGNATURE", "x").env("WAYLAND_DISPLAY", "wayland-9");
        let mut child = Killed(c.spawn().unwrap());
        let mut out = BufReader::new(child.0.stdout.take().unwrap());
        let (mut text, mut info) = (String::new(), None);
        while info.is_none() && out.read_line(&mut text).unwrap() > 0 {
            info = serde_json::from_str::<Value>(&text).ok();
        }
        (child, info.unwrap())
    };
    let req = |info: &Value, method: &str, path: &str, body: Value| http(info["port"].as_u64().unwrap() as u16, method, path, &[("X-Tell-Token", info["token"].as_str().unwrap())], &body);
    let (one, first) = ui();
    assert_eq!(req(&first, "GET", "/api/status", Value::Null).json()["capabilities"]["clips"], true);
    let started = req(&first, "POST", "/api/clips/record/start", json!({"title": "Absturz"}));
    assert_eq!(started.code, 200, "{}", started.body);
    let id = started.json()["recording"]["id"].as_str().unwrap().to_string();
    let voice = at("tell/data/clips").join(&id).join(".partial/audio.wav");
    eventually("Ton auf der Platte", || fs::metadata(&voice).is_ok_and(|m| m.len() > 100));
    let pids = || fs::read_to_string(at("pids")).unwrap_or_default().split_whitespace().map(|p| p.parse::<u32>().unwrap()).collect::<Vec<_>>();
    assert!(pids().len() == 4 && pids().into_iter().all(alive));
    drop(one); // SIGKILL: kein Aufräumen in Tell selbst
    eventually("Mikrofon und Rekorder enden mit Tell", || !pids().into_iter().any(alive));
    assert!(voice.is_file());
    let (_two, second) = ui();
    let listed = req(&second, "GET", "/api/clips", Value::Null).json();
    assert!(listed["items"][0]["id"] == id.as_str() && listed["items"][0]["title"] == "Absturz", "{listed}");
    assert!(!voice.exists());
}

struct Killed(Child);
impl Drop for Killed {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

// MARK: Teilen

#[test]
fn clips_travel_over_tls_only_with_nothing_in_the_arguments() {
    let relay = Relay::start();
    let tmp = tempfile::tempdir().unwrap();
    let transport = CurlClipTransport { program: relay.path("bin/curl"), ..CurlClipTransport::new(tmp.path()) };
    let video = tmp.path().join("video \"1\".mp4");
    fs::File::create(&video).unwrap().set_len(3 << 20).unwrap();
    let request = |method: &str, url: &str, body: HttpBody| HttpRequest {
        method: method.into(),
        url: url.into(),
        headers: vec![("Authorization".into(), "Bearer geheim".into()), ("X-Tell-Title".into(), "Demo%20Video".into())],
        body,
    };
    let at = "https://localhost/upload/abc";
    for bad in ["http://localhost/upload/abc", "file:///etc/passwd", "https://u:p@localhost/upload/abc", "kaputt"] {
        assert!(transport.send(&request("PUT", bad, HttpBody::None)).is_err(), "{bad}");
    }
    let mut smuggled = request("PUT", at, HttpBody::None);
    smuggled.headers[0].1 = "x\"\nurl = \"https://localhost/b".into();
    assert!(transport.send(&smuggled).is_err());
    smuggled.headers[0] = ("X: y\nZ".into(), "1".into());
    assert!(transport.send(&smuggled).is_err());
    assert_eq!((relay.argv().as_str(), relay.log().len()), ("", 0), "curl lief trotzdem");

    let sent = transport.send(&request("PUT", at, HttpBody::File(video))).unwrap();
    assert_eq!((sent.status, serde_json::from_slice::<Value>(&sent.body).unwrap()["url"].as_str()), (201, Some("https://localhost/c/abc")));
    assert_eq!(transport.send(&request("PUT", "https://localhost/upload/abc?teil=meta", HttpBody::Bytes(b"{}".to_vec()))).unwrap().status, 201);
    assert_eq!(transport.send(&request("DELETE", at, HttpBody::None)).unwrap().status, 200);
    let log = relay.log();
    assert_eq!(log.iter().map(|l| (l["method"].as_str().unwrap(), l["size"].as_u64().unwrap())).collect::<Vec<_>>(), [("PUT", 3 << 20), ("PUT", 2), ("DELETE", 0)]);
    assert!(log.iter().all(|l| l["bearer"] == "Bearer geheim" && l["title"] == "Demo%20Video"));
    assert_eq!(relay.argv(), "--disable\n--config\n-\n".repeat(3), "in den Argumenten steht nichts sonst");
    assert!(files(&tmp.path().join("data/clip-upload")).is_empty(), "Inhalt blieb liegen");
    relay.mode("redirect");
    assert_eq!(transport.send(&request("PUT", at, HttpBody::None)).unwrap().status, 302);
    assert_eq!(relay.log().len(), 4, "Umleitung verfolgt");
    relay.mode("stall");
    let hasty = CurlClipTransport { max_time: Duration::from_secs(1), ..transport.clone() };
    assert!(hasty.send(&request("PUT", at, HttpBody::None)).unwrap_err().contains("nicht rechtzeitig"));
    let gone = CurlClipTransport { program: tmp.path().join("curl"), ..transport };
    assert!(gone.send(&request("PUT", at, HttpBody::None)).unwrap_err().contains("curl fehlt"));
}

#[test]
fn a_shared_clip_reaches_the_server_and_a_sealed_one_never_does() {
    let relay = Relay::start();
    let mut w = World::new("x11", X11);
    w.runtime.transport = Arc::new(CurlClipTransport { program: relay.path("bin/curl"), ..CurlClipTransport::new(&w.runtime.home) });
    w.app = World::app(&w.runtime);
    w.call("POST", "/api/clips/worker", json!({"url": "https://localhost", "token": "geheim"})).unwrap();
    let video = |privacy| {
        let p = w.store().begin_video("Demo".into(), String::new(), privacy, StudioStyle::Original, 1.).unwrap();
        fs::write(p.video_path(), tiny_mp4()).unwrap();
        w.store().finalize_video(&p, Default::default()).unwrap().id
    };
    let sealed = video(ClipPrivacy::Standard);
    fs::write(w.clips().join(&sealed).join(SEAL_FILE), b"local").unwrap();
    for id in [sealed, video(ClipPrivacy::Local), video(ClipPrivacy::Confidential)] {
        assert_eq!(w.call("POST", &format!("/api/clips/{id}/share"), Value::Null).unwrap_err().0, 403);
    }
    assert!(relay.log().is_empty(), "ein lokales Video ging ins Netz");
    let open = video(ClipPrivacy::Standard);
    w.call("POST", &format!("/api/clips/{open}/share"), Value::Null).unwrap();
    let state = || w.call("GET", &format!("/api/clips/{open}/share"), Value::Null).unwrap();
    eventually("geteilt", || state()["state"] != "uploading");
    assert_eq!(state()["state"], "shared", "{}", state());
    assert_eq!(relay.log()[0]["size"], tiny_mp4().len());
}

#[test]
fn export_copies_or_cuts_without_reencoding() {
    let w = World::new("x11", X11);
    let (src, dst) = (w.dir.path().join("a.mp4"), w.dir.path().join("b.mp4"));
    fs::write(&src, b"genau diese Bytes").unwrap();
    w.runtime.export_video(&src, &dst, None).unwrap();
    assert_eq!(fs::read(&dst).unwrap(), b"genau diese Bytes");
    assert!(w.runner.calls().is_empty());
    w.runtime.export_video(&src, &dst, Some((1.5, 4.))).unwrap();
    let line = w.runner.lines().pop().unwrap();
    assert!(line.contains("-ss 1.500 -to 4.000 -i") && line.contains("-c copy -movflags +faststart"), "{line}");
    assert!(World::new("x11", &[]).runtime.export_video(&src, &dst, Some((1., 2.))).unwrap_err().contains("`ffmpeg`"));
}

// MARK: Echte Werkzeuge

/// Das Bild brach nach 5 s ab, der Ton lief 7 s. Gerettet wird der ganze Ton, vom ersten bis zum letzten Wort.
#[test]
fn a_rescued_video_keeps_the_whole_voice_when_the_picture_ended_early() {
    if !["ffmpeg", "ffprobe"].iter().all(|t| SystemRunner.exists(t)) {
        eprintln!("übersprungen: ffmpeg fehlt");
        return;
    }
    let w = World::new("x11", &[]);
    let partial = w.store().begin_video("Absturz".into(), String::new(), ClipPrivacy::Local, StudioStyle::Original, 1.).unwrap();
    // Nur die erste und die letzte halbe Sekunde sind laut
    let (rate, len) = (16_000, 7 * 16_000);
    let tone = |i: usize| if i < rate / 2 || i >= len - rate / 2 { ((i as f64 * 440. * std::f64::consts::TAU / rate as f64).sin() * 8_000.) as i16 } else { 0 };
    fs::write(partial.audio_path(), tell_core::wav::encode(&(0..len).map(tone).collect::<Vec<_>>(), rate as u32)).unwrap();
    let made = Command::new("ffmpeg")
        .args(["-loglevel", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=30:duration=5", "-c:v", "libx264", "-preset", "veryfast", "-g", "30"])
        .arg(partial.dir.join("screen.mkv"))
        .status()
        .unwrap();
    assert!(made.success());

    let mut runtime = w.runtime.clone();
    runtime.audio.runner = Arc::new(RealFfmpeg(w.runner.clone()));
    World::app(&runtime);
    let clip = w.store().get(&partial.clip.id).unwrap();
    let out = Command::new("ffmpeg").args(["-loglevel", "error", "-nostdin", "-i"]).arg(w.store().video_path(&clip.id).unwrap()).args(["-map", "0:a:0", "-f", "s16le", "-"]).output().unwrap();
    let pcm: Vec<i16> = out.stdout.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
    let peak = |from: f64, to: f64| pcm.iter().skip((from * rate as f64) as usize).take(((to - from) * rate as f64) as usize).map(|s| s.unsigned_abs()).max().unwrap_or(0);
    let (first, quiet, last) = (peak(0., 0.5), peak(3., 4.), peak(6.6, 6.9));
    eprintln!("PCM-Spitzen im geretteten Video: Anfang {first}, Mitte {quiet}, Ende {last}");
    assert!(first > 4_000 && quiet < 100 && last > 4_000, "Stimme fehlt: Anfang {first}, Mitte {quiet}, Ende {last}");
    assert!((clip.duration_sec - 7.).abs() < 0.2, "{}", clip.duration_sec);
    assert!(!partial.dir.exists());
}

/// Echtes `ffmpeg` auf einem leeren Xvfb-Bildschirm: Foto, Video mit Ton, Zuschnitt. Ohne die Programme gibt es nichts zu prüfen.
#[test]
fn real_ffmpeg_records_h264_with_aac_from_an_empty_x_server() {
    use std::io::{BufRead, BufReader};
    if !["Xvfb", "ffmpeg", "ffprobe"].iter().all(|t| SystemRunner.exists(t)) {
        eprintln!("übersprungen: Xvfb oder ffmpeg fehlt");
        return;
    }
    let mut server = Killed(Command::new("Xvfb").args(["-displayfd", "1", "-nolisten", "tcp", "-screen", "0", "641x361x24"]).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().unwrap());
    let mut number = String::new();
    BufReader::new(server.0.stdout.take().unwrap()).read_line(&mut number).unwrap();
    let display = format!(":{}", number.trim());

    let w = World::new("x11", &["pw-record"]);
    let mut runtime = w.runtime.clone();
    runtime.audio.runner = Arc::new(RealFfmpeg(w.runner.clone()));
    runtime.env = Arc::new(move |k| (k == "DISPLAY").then(|| display.clone()));
    // Ton in Echtzeit wie ein Mikrofon. `-re` schickte die erste halbe Sekunde auf einmal
    runtime.audio.launch = Arc::new(|_| {
        let mut c = Command::new("ffmpeg");
        c.args(["-loglevel", "error", "-nostdin", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000:samples_per_frame=160,arealtime", "-f", "s16le", "-ac", "1", "-flush_packets", "1", "-"]);
        c
    });
    runtime.launch = Arc::new(|program, args| {
        let mut c = Command::new(program);
        c.args(args);
        c
    });
    let size = |target| tell_desktop::clips::decode_png(&runtime.capture(&target).unwrap().1).map(|p| (p.0, p.1)).unwrap();
    assert_eq!(size(ShotTarget::Screen), (641, 361));
    assert_eq!(size(ShotTarget::Region(10, 20, 101, 51)), (101, 51));

    let app = World::app(&runtime);
    let call = |method: &str, path: &str, body: Value| app.route(method, path, &body).unwrap_or_else(|RpcError(code, m)| panic!("{path}: {code} {m}"));
    let id = call("POST", "/api/clips/record/start", json!({}))["recording"]["id"].as_str().unwrap().to_string();
    let elapsed = || call("GET", "/api/clips/record/status", Value::Null)["recording"]["elapsedSec"].as_f64().unwrap();
    eventually("3 s aufgenommen", || elapsed() > 3.);
    let done = call("POST", "/api/clips/record/stop", Value::Null);
    assert!(done["warning"].is_null(), "{done}");
    let item = &done["item"];
    // Ungerade Seiten werden gerade, sonst lehnt H.264 sie ab
    assert_eq!((item["width"].as_u64(), item["height"].as_u64(), item["transcript"].as_str()), (Some(640), Some(360), Some("Hier sieht man den neuen Header.")));
    let probe = |path: &Path| {
        let out = Command::new("ffprobe").args(["-v", "error", "-show_entries", "stream=codec_name,duration", "-of", "json"]).arg(path).output().unwrap();
        let v: Value = serde_json::from_slice(&out.stdout).unwrap();
        v["streams"].as_array().unwrap().iter().map(|s| (s["codec_name"].as_str().unwrap().to_string(), s["duration"].as_str().unwrap().parse::<f64>().unwrap())).collect::<Vec<_>>()
    };
    let video = w.clips().join(&id).join("video.mp4");
    let streams = probe(&video);
    assert_eq!((streams[0].0.as_str(), streams[1].0.as_str()), ("h264", "aac"));
    assert!(streams[0].1 > 2. && (streams[0].1 - streams[1].1).abs() < 0.3, "Bild und Ton laufen auseinander: {streams:?}");
    let bytes = fs::read(&video).unwrap();
    let find = |tag: &[u8]| bytes.windows(4).position(|w| w == tag).unwrap();
    assert!(find(b"moov") < find(b"mdat"), "ohne faststart");
    assert!(fs::read(w.clips().join(&id).join("thumb.png")).unwrap().starts_with(b"\x89PNG"));
    call("POST", &format!("/api/clips/{id}/trim"), json!({"start": 1.0, "end": 2.0}));
    let out = call("POST", &format!("/api/clips/{id}/export"), json!({}));
    let cut = Path::new(out["folder"].as_str().unwrap()).join(out["name"].as_str().unwrap());
    let streams = probe(&cut);
    assert!(streams.len() == 2 && streams[0].1 > 0.9 && streams[0].1 < 2.2, "{streams:?}");
}
