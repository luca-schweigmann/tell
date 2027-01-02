//! Videos und App-Shots unter Linux hinter [`tell_desktop::extensions::ClipRuntime`]. Galerie, Datenschutz-Profile, Teilen und
//! Zuschnitt macht der gemeinsame Kern; hier kommen Vordergrundfenster, Foto, Zwischenablage und Aufnahme ([`crate::clip_video`])
//! dazu, alles über die Werkzeuge des Desktops:
//!
//! | | Hyprland, Sway | X11 |
//! |---|---|---|
//! | Foto | `grim` | `import`, `scrot` oder `ffmpeg` |
//! | Fenster | `hyprctl`, `swaymsg` | `xdotool` |
//! | Bereich | `slurp` | `slop` |
//! | Video | `wf-recorder` | `ffmpeg` |
//!
//! Zusagen:
//! - **Im Zweifel kein Foto.** Ist der Bildschirm gesperrt, das Fenster unbekannt oder wechselt es beim Prüfen, bleibt
//!   [`ClipRuntime::shot_contexts`] leer, und der Kern lehnt ab. GNOME und KDE mit Wayland nennen das Fenster niemandem.
//! - **Nichts liegt vor der Prüfung auf der Platte.** Jedes Foto kommt über stdout.
//! - **Ein fehlendes Werkzeug wird beim Namen genannt**, nie mit „abgebrochen“ verwechselt.

use crate::{
    clip_http::CurlClipTransport,
    clip_video,
    clipboard::candidates,
    linux_capture::Audio,
    meetings::{lock_file, locked_by, LocalModel, Recognition},
};
use serde_json::Value;
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tell_core::{
    cli::Ctx,
    platform::{detect_backend, linux, Chord, CommandRunner, HotkeyBackend, RunOptions},
};
use tell_desktop::{
    appshot::{gate_all, Settings, ShotContext},
    clip_share::HttpTransport,
    clips::{ClipStore, PartialVideo},
    extensions::{ActiveVideoClip, ClipRuntime, ClipsExtension, ShotTarget, VideoRecordRequest},
    server::{Extension, RpcError, RpcResult},
};

const PNG: &[u8] = b"\x89PNG\r\n\x1a\n";
const MAX_SHOT: usize = 128 << 20;
/// So lange darf das Aufziehen eines Bereichs dauern
const PICKING: Duration = Duration::from_secs(120);
const GNOME_KDE: &str = "Unter GNOME und KDE mit Wayland geht das noch nicht: Der Desktop verrät Tell nicht, welches Fenster vorn ist. Hyprland, Sway und X11 gehen.";

pub type Rect = (i32, i32, i32, i32);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Desk {
    Hyprland,
    Sway,
    X11,
    /// Wayland ohne Auskunft über Fenster (GNOME, KDE) oder gar kein Desktop
    Other,
}

/// Vorderes Fenster, in Bildschirmkoordinaten
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Front {
    pub id: isize,
    pub title: String,
    pub rect: Rect,
}

#[derive(Clone)]
pub struct LinuxClipRuntime {
    pub home: PathBuf,
    /// Abfragen und Mikrofon wie bei Meetings
    pub audio: Audio,
    pub backend: HotkeyBackend,
    pub env: Arc<dyn Fn(&str) -> Option<String> + Send + Sync>,
    /// App des vorderen Fensters
    pub front_app: Arc<dyn Fn() -> Option<String> + Send + Sync>,
    /// Start des Bildschirm-Rekorders
    pub launch: Arc<dyn Fn(&str, &[String]) -> Command + Send + Sync>,
    pub recognition: Arc<dyn Recognition>,
    pub transport: Arc<dyn HttpTransport>,
    /// Aufnahme dieses Prozesses, siehe [`LinuxClips`]
    pub(crate) recording: Arc<Mutex<Option<String>>>,
}

impl LinuxClipRuntime {
    pub fn new(home: &Path, audio: Audio, env: impl Fn(&str) -> Option<String> + Send + Sync + 'static, recognition: Arc<dyn Recognition>) -> Self {
        let backend = detect_backend(&env, "linux").backend;
        let (asked, runner) = (backend.clone(), audio.runner.clone());
        Self {
            home: home.to_path_buf(),
            audio,
            backend,
            env: Arc::new(env),
            front_app: Arc::new(move || linux::active_app(&asked, &*runner)),
            launch: Arc::new(|program, args| {
                let mut c = Command::new(program);
                c.args(args);
                c
            }),
            recognition,
            transport: Arc::new(CurlClipTransport::new(home)),
            recording: Arc::default(),
        }
    }

    pub(crate) fn runner(&self) -> &dyn CommandRunner {
        &*self.audio.runner
    }

    pub fn desk(&self) -> Desk {
        match self.backend {
            HotkeyBackend::Hyprland => Desk::Hyprland,
            HotkeyBackend::X11 => Desk::X11,
            _ if self.runner().exists("swaymsg") => Desk::Sway,
            _ => Desk::Other,
        }
    }

    fn ask(&self, program: &str, args: &[&str]) -> Option<String> {
        self.runner().run(program, args, &RunOptions::default()).ok().filter(|o| o.success()).map(|o| o.stdout_str())
    }
    fn ask_json(&self, program: &str, args: &[&str]) -> Option<Value> {
        serde_json::from_str(&self.ask(program, args)?).ok()
    }

    pub fn front(&self) -> Option<Front> {
        match self.desk() {
            Desk::Hyprland => {
                let w = self.ask_json("hyprctl", &["activewindow", "-j"])?;
                let id = i64::from_str_radix(w["address"].as_str()?.trim_start_matches("0x"), 16).ok()?;
                let n = |k: &str, i: usize| w[k][i].as_i64().and_then(|n| i32::try_from(n).ok());
                let rect = (n("at", 0)?, n("at", 1)?, n("size", 0)?, n("size", 1)?);
                Some(Front { id: id as isize, title: w["title"].as_str().unwrap_or("").into(), rect })
            }
            Desk::Sway => {
                let tree = self.ask_json("swaymsg", &["-t", "get_tree", "-r"])?;
                let w = focused(&tree)?;
                let n = |k: &str| w["rect"][k].as_i64().and_then(|n| i32::try_from(n).ok());
                let rect = (n("x")?, n("y")?, n("width")?, n("height")?);
                Some(Front { id: w["id"].as_i64()? as isize, title: w["name"].as_str().unwrap_or("").into(), rect })
            }
            Desk::X11 => {
                let id = self.ask("xdotool", &["getactivewindow"])?.trim().parse::<u32>().ok()?;
                let window = id.to_string();
                let geometry = self.ask("xdotool", &["getwindowgeometry", "--shell", &window])?;
                let n = |k: &str| geometry.lines().find_map(|l| l.strip_prefix(k)?.strip_prefix('=')?.trim().parse::<i32>().ok());
                let rect = (n("X")?, n("Y")?, n("WIDTH")?, n("HEIGHT")?);
                let title = self.ask("xdotool", &["getwindowname", &window]).unwrap_or_default();
                Some(Front { id: id as isize, title: title.trim().into(), rect })
            }
            Desk::Other => None,
        }
        .filter(|f| f.id != 0 && f.rect.2 > 0 && f.rect.3 > 0)
    }

    /// Vorderes Fenster oder der Grund, warum es keins gibt
    fn window(&self) -> Result<Front, String> {
        match self.desk() {
            Desk::Other => return Err(GNOME_KDE.into()),
            Desk::X11 if !self.runner().exists("xdotool") => return Err("Für einzelne Fenster fehlt `xdotool` (Paket xdotool).".into()),
            _ => {}
        }
        self.front().ok_or_else(|| "Kein Fenster vorne.".into())
    }

    /// Bildschirm mit dem vorderen Fenster (Wayland); `None`: alle
    fn output(&self) -> Option<String> {
        let all = match self.desk() {
            Desk::Hyprland => self.ask_json("hyprctl", &["monitors", "-j"])?,
            Desk::Sway => self.ask_json("swaymsg", &["-t", "get_outputs", "-r"])?,
            _ => return None,
        };
        all.as_array()?.iter().find(|o| o["focused"] == true)?["name"].as_str().map(str::to_string)
    }

    fn shoot(&self, program: &str, args: &[&str]) -> Result<Vec<u8>, String> {
        let options = RunOptions { timeout: Duration::from_secs(20), max_output: Some(MAX_SHOT), ..RunOptions::default() };
        let out = self.runner().run(program, args, &options).map_err(|e| format!("{program} lief nicht: {e}"))?;
        if out.success() && out.stdout.starts_with(PNG) {
            return Ok(out.stdout);
        }
        Err(format!("{program} lieferte kein Bild: {}", last_line(&out.stderr)))
    }

    fn shoot_x11(&self, target: &ShotTarget, rect: Option<Rect>) -> Result<Vec<u8>, String> {
        let root = ["-silent", "-window", "root"].map(String::from).to_vec();
        let crop = rect.map(|(x, y, w, h)| format!("{w}x{h}{x:+}{y:+}"));
        let import = match (target, &crop) {
            (ShotTarget::Window(id), _) => vec!["-silent".into(), "-window".into(), id.to_string()],
            (_, Some(crop)) => [root, vec!["-crop".into(), crop.clone(), "+repage".into()]].concat(),
            _ => root,
        };
        let mut scrot = vec!["--silent".to_string()];
        if let Some((x, y, w, h)) = rect {
            scrot.extend(["--autoselect".into(), format!("{x},{y},{w},{h}")]);
        }
        let mut ffmpeg: Vec<String> = ["-hide_banner", "-loglevel", "error", "-nostdin"].map(String::from).to_vec();
        ffmpeg.extend(clip_video::x11_input(&(self.env)("DISPLAY").unwrap_or_default(), rect, self.screen_size()));
        ffmpeg.extend(["-frames:v", "1", "-c:v", "png", "-f", "image2pipe"].map(String::from));
        let mut failed = None;
        for (program, mut args, out) in [("import", import, "png:-"), ("scrot", scrot, "-"), ("ffmpeg", ffmpeg, "-")] {
            if !self.runner().exists(program) {
                continue;
            }
            args.push(out.into());
            match self.shoot(program, &args.iter().map(String::as_str).collect::<Vec<_>>()) {
                Ok(png) => return Ok(png),
                Err(e) => failed = Some(e),
            }
        }
        Err(failed.unwrap_or_else(|| "Für App-Shots fehlt `import` (Paket imagemagick), `scrot` oder `ffmpeg`.".into()))
    }

    /// Größe des ganzen X11-Bildschirms, um Bereiche darauf zu begrenzen
    fn screen_size(&self) -> Option<(i32, i32)> {
        let line = self.ask("xdotool", &["getdisplaygeometry"])?;
        let mut n = line.split_whitespace().map(|n| n.parse::<i32>().ok());
        Some((n.next()??, n.next()??)).filter(|(w, h)| *w > 0 && *h > 0)
    }

    fn locked(&self) -> bool {
        linux::screen_locked(&self.backend, self.runner())
    }

    /// Was der Bildschirm-Rekorder aufnehmen soll, mit allen Voraussetzungen
    pub(crate) fn screen_command(&self, request: &VideoRecordRequest, to: &Path) -> Result<(&'static str, Vec<String>, String), String> {
        let x11 = match self.desk() {
            Desk::Other => return Err(GNOME_KDE.into()),
            desk => desk == Desk::X11,
        };
        if !self.runner().exists("ffmpeg") {
            return Err("Für Videos fehlt `ffmpeg` (Paket ffmpeg).".into());
        }
        if !x11 && !self.runner().exists("wf-recorder") {
            return Err("Für Videos fehlt `wf-recorder` (Paket wf-recorder).".into());
        }
        // Ohne scheiterte erst der Stopp
        if !self.runner().exists("ffprobe") {
            return Err("Für Videos fehlt `ffprobe` (Paket ffmpeg).".into());
        }
        let (rect, title) = match request.mode.as_str() {
            "window" => {
                let front = self.window()?;
                // Ein einzelnes Fenster verdient dieselbe Prüfung wie sein Foto
                gate_all(&self.shot_contexts(&ShotTarget::Window(front.id)), &Settings::load(&self.home)).map_err(|b| b.notice())?;
                (Some(front.rect), front.title)
            }
            "region" => (Some(request.region.ok_or("Kein Bereich gewählt.")?), String::new()),
            _ => (None, String::new()),
        };
        if x11 {
            let display = (self.env)("DISPLAY").filter(|d| !d.is_empty()).ok_or("Kein X11-Bildschirm ($DISPLAY fehlt).")?;
            return Ok(("ffmpeg", clip_video::x11_args(&display, rect, self.screen_size(), to), title));
        }
        let output = if rect.is_none() { self.output() } else { None };
        Ok(("wf-recorder", clip_video::wayland_args(output.as_deref(), rect, to), title))
    }
}

/// Fokussiertes Fenster im Sway-Baum. Ein leerer Arbeitsbereich ist keins.
fn focused(node: &Value) -> Option<&Value> {
    if node["focused"] == true {
        return (node["app_id"].is_string() || node["window_properties"].is_object()).then_some(node);
    }
    ["nodes", "floating_nodes"].iter().filter_map(|k| node[k].as_array()).flatten().find_map(focused)
}

pub(crate) fn last_line(stderr: &[u8]) -> String {
    let text = String::from_utf8_lossy(stderr);
    let line = text.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or("keine Meldung");
    line.chars().filter(|c| !c.is_control()).take(200).collect()
}

/// Namen, unter denen eine App gesperrt sein kann: `org.keepassxc.KeePassXC` auch als `KeePassXC`, `proton-pass` als
/// `proton pass`. Jeder muss durch die Sperrliste.
fn app_names(app: &str) -> Vec<String> {
    let mut names = vec![app.to_string(), app.replace(['-', '_'], " ")];
    names.extend(app.split('.').filter(|s| !s.is_empty()).map(str::to_string));
    names.dedup();
    names
}

impl ClipRuntime for LinuxClipRuntime {
    /// Eine Haupttaste mit mindestens einem Modifier, die X11 kennt. Maustasten gehen nicht.
    fn video_key_ok(&self, chord: &Chord) -> bool {
        #[cfg(target_os = "linux")]
        let known = tell_core::platform::x11::grab_plan(chord).is_ok();
        #[cfg(not(target_os = "linux"))]
        let known = true;
        known && chord.key().is_some() && !chord.modifiers().is_empty()
    }

    fn shot_target(&self, mode: &str) -> Result<ShotTarget, String> {
        if self.desk() == Desk::Other {
            return Err(GNOME_KDE.into());
        }
        match mode {
            "window" => self.window().map(|f| ShotTarget::Window(f.id)),
            "region" => self.choose_region().map(|(x, y, w, h)| ShotTarget::Region(x, y, w, h)),
            _ => Ok(ShotTarget::Screen),
        }
    }

    /// Leer heißt gesperrt: Sperrbildschirm, unbekannte App, oder das Ziel ist nicht (mehr) das vordere Fenster.
    /// Passwortfelder verrät kein Linux-Desktop, deshalb bleibt `password_field` hier immer `false`.
    fn shot_contexts(&self, target: &ShotTarget) -> Vec<ShotContext> {
        let in_front = || match target {
            ShotTarget::Window(id) => self.front().is_some_and(|f| f.id == *id),
            _ => true,
        };
        if self.locked() || !in_front() {
            return vec![];
        }
        let Some(app) = (self.front_app)() else { return vec![] };
        if !in_front() {
            return vec![];
        }
        app_names(&app).into_iter().map(|name| ShotContext { exe: Some(name), ..ShotContext::default() }).collect()
    }

    fn capture(&self, target: &ShotTarget) -> Result<(String, Vec<u8>), String> {
        let (title, rect) = match *target {
            ShotTarget::Screen => ("Bildschirm".to_string(), None),
            ShotTarget::Region(x, y, w, h) => ("Bildschirmbereich".into(), Some((x, y, w, h))),
            ShotTarget::Window(id) => {
                let front = self.front().filter(|f| f.id == id).ok_or("Das Fenster ist nicht mehr vorn.")?;
                (front.title, Some(front.rect))
            }
        };
        if self.desk() == Desk::X11 {
            return Ok((title, self.shoot_x11(target, rect)?));
        }
        if !self.runner().exists("grim") {
            return Err("Für App-Shots fehlt `grim` (Paket grim).".into());
        }
        let mut args = vec![];
        match rect {
            Some((x, y, w, h)) => args.extend(["-g".to_string(), format!("{x},{y} {w}x{h}")]),
            None => args.extend(self.output().into_iter().flat_map(|o| ["-o".to_string(), o])),
        }
        args.push("-".into());
        Ok((title, self.shoot("grim", &args.iter().map(String::as_str).collect::<Vec<_>>())?))
    }

    /// Bild und Text zugleich, wo der Desktop mehrere Formate kann; sonst beim App-Shot das Bild, beim Video der Text mit dem
    /// Link. Geht das Bild nicht, kommt der Text an.
    fn copy_clip(&self, markdown: &str, png_path: &Path) -> Result<(), String> {
        let runner = self.runner();
        let png = fs::read(png_path).ok().filter(|b| b.starts_with(PNG));
        if let Some(png) = png.as_ref().filter(|_| runner.serves_formats()) {
            let text = |mime: &str| (mime.to_string(), markdown.as_bytes().to_vec());
            let formats = [("image/png".to_string(), png.clone()), text("text/plain;charset=utf-8"), text("text/plain")];
            if runner.serve_formats(&formats, None).is_ok_and(|served| served) {
                return Ok(());
            }
        }
        let set = |k: &str| (self.env)(k).is_some_and(|v| !v.trim().is_empty());
        let tools: Vec<_> = candidates(set("WAYLAND_DISPLAY"), set("DISPLAY")).iter().filter(|(p, _)| runner.exists(p)).collect();
        if tools.is_empty() {
            return Err("Zum Kopieren fehlt `wl-copy` (Paket wl-clipboard) oder `xclip`.".into());
        }
        let shot = png.filter(|_| png_path.file_name().is_some_and(|n| n == "shot.png"));
        let image = shot.map(|png| (png, &["-t", "image/png"][..]));
        let text = (markdown.as_bytes().to_vec(), &[][..]);
        let mut failed = String::new();
        for (data, kind) in image.into_iter().chain([text]) {
            for (program, args) in &tools {
                // Beide Werkzeuge laufen im Hintergrund weiter und hielten eine mitgelesene Ausgabe offen
                let options = RunOptions { stdin: Some(data.clone()), capture: false, ..RunOptions::default() };
                match runner.run(program, &[args, kind].concat(), &options) {
                    Ok(o) if o.success() => return Ok(()),
                    Ok(o) => failed = format!("{program} endete mit {}", o.status),
                    Err(e) => failed = format!("{program}: {e}"),
                }
            }
        }
        Err(format!("Kopieren ging nicht ({failed})."))
    }

    fn start_video(&self, store: &ClipStore, partial: PartialVideo, request: &VideoRecordRequest) -> Result<Box<dyn ActiveVideoClip>, String> {
        if self.locked() {
            return Err("Der Bildschirm ist gesperrt. Nichts aufgenommen.".into());
        }
        Ok(Box::new(clip_video::LinuxVideoClip::start(self, store.clone(), partial, request)?))
    }

    fn share_transport(&self) -> Option<Arc<dyn HttpTransport>> {
        Some(self.transport.clone())
    }

    fn pick_region(&self) -> Option<Rect> {
        self.choose_region().ok()
    }

    fn choose_region(&self) -> Result<Rect, String> {
        let (program, package) = match self.desk() {
            Desk::Other => return Err(GNOME_KDE.into()),
            Desk::X11 => ("slop", "slop"),
            _ => ("slurp", "slurp"),
        };
        if !self.runner().exists(program) {
            return Err(format!("Zum Aufziehen eines Bereichs fehlt `{program}` (Paket {package})."));
        }
        let options = RunOptions { timeout: PICKING, ..RunOptions::default() };
        let out = self.runner().run(program, &["-f", "%x %y %w %h"], &options).ok().filter(|o| o.success()).ok_or("Kein Bereich gewählt.")?;
        let n: Vec<i32> = out.stdout_str().split_whitespace().map_while(|n| n.parse().ok()).collect();
        match n[..] {
            [x, y, w, h] if w >= 16 && h >= 16 => Ok((x, y, w, h)),
            [_, _, _, _] => Err("Der Bereich ist zu klein.".into()),
            _ => Err("Kein Bereich gewählt.".into()),
        }
    }

    fn export_video(&self, src: &Path, dst: &Path, trim: Option<(f64, f64)>) -> Result<(), String> {
        match trim {
            None => fs::copy(src, dst).map(|_| ()).map_err(|e| e.to_string()),
            Some((from, to)) => clip_video::cut(self.runner(), src, dst, from, to),
        }
    }
}

// MARK: Erweiterung

/// Eine laufende Aufnahme gehört dem Prozess, der sie begann: `tell ui` kann mehrfach laufen, und ein zweites Fenster darf sie
/// weder löschen noch als „unterbrochen“ anbieten.
pub struct LinuxClips {
    inner: ClipsExtension,
    home: PathBuf,
    recording: Arc<Mutex<Option<String>>>,
}

pub(crate) fn lock_path(home: &Path) -> PathBuf {
    home.join("clip.lock")
}

impl LinuxClips {
    pub fn new(runtime: LinuxClipRuntime) -> Self {
        let (home, recording) = (runtime.home.clone(), runtime.recording.clone());
        // Nur wenn gerade niemand aufnimmt: sonst griffe das Retten in eine laufende Aufnahme
        if let Ok(Some(mut lock)) = fs::create_dir_all(&home).and_then(|()| lock_file(&lock_path(&home))) {
            // Ohne Kennung gilt die Sperre für jede Aufnahme, siehe `locked_by`
            let _ = lock.name("");
            let store = ClipStore::new(&home);
            clip_video::recover(&store, runtime.runner());
            let _ = store.recover_partials();
        }
        Self { inner: ClipsExtension::without_recovery(&home, Arc::new(runtime)), home, recording }
    }

    fn elsewhere(&self, id: &str) -> bool {
        let here = self.recording.lock().unwrap_or_else(PoisonError::into_inner).as_deref() == Some(id);
        !here && locked_by(&lock_path(&self.home), id)
    }
}

impl Extension for LinuxClips {
    fn handle(&self, method: &str, path: &str, body: &Value) -> RpcResult {
        if method == "GET" && path == "/api/clips" {
            let mut all = self.inner.handle(method, path, body)?;
            if let Some(left) = all["recoverable"].as_array_mut() {
                // Nach der Sperre noch einmal nachsehen: Der Abschluss kann seit dem Lesen der Liste geendet haben
                let store = ClipStore::new(&self.home);
                let interrupted = |id: &str| !self.elsewhere(id) && store.partial(id).is_ok_and(|p| p.is_some());
                left.retain(|c| interrupted(c["id"].as_str().unwrap_or("")));
            }
            return Ok(all);
        }
        if method == "DELETE" {
            let running = || RpcError(409, "Diese Aufnahme läuft noch in einem anderen Tell-Fenster.".into());
            let id = path.strip_prefix("/api/clips/").unwrap_or("");
            if id.ends_with("/partial") {
                // Ohne Sperre nie löschen, und bis nach dem Löschen halten: So lange rettet und sichert kein anderes Fenster
                let _held = lock_file(&lock_path(&self.home))
                    .map_err(|e| RpcError(409, format!("Aufnahme-Sperre nicht nutzbar: {e}")))?
                    .ok_or_else(|| RpcError(409, "Tell nimmt gerade auf oder sichert ein Video. Bitte danach verwerfen.".into()))?;
                return self.inner.handle(method, path, body);
            }
            // Ein fertiger Clip ist nie die laufende Aufnahme
            let finished = || ClipStore::new(&self.home).get(id).is_ok();
            if !matches!(id, "" | "worker") && !id.contains('/') && !finished() && self.elsewhere(id) {
                return Err(running());
            }
        }
        self.inner.handle(method, path, body)
    }
    fn handle_binary(&self, method: &str, path: &str) -> Option<Result<(String, Vec<u8>), RpcError>> {
        self.inner.handle_binary(method, path)
    }
    fn handle_media(&self, method: &str, path: &str) -> Option<Result<(String, PathBuf), RpcError>> {
        self.inner.handle_media(method, path)
    }
}

/// Umgebung, die [`LinuxClipRuntime`] braucht
const ENV: [&str; 7] = ["DISPLAY", "WAYLAND_DISPLAY", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP", "HYPRLAND_INSTANCE_SIGNATURE", "SWAYSOCK", "HOME"];

/// Videos und App-Shots für `tell ui`
pub fn extension(ctx: &Ctx) -> LinuxClips {
    let home = ctx.home();
    let env: Vec<(&str, String)> = ENV.iter().filter_map(|k| Some((*k, (ctx.env)(k)?))).collect();
    let recognition = LocalModel { home: home.clone(), bundle_dir: ctx.bundle_dir.clone() };
    let env = move |k: &str| env.iter().find(|(name, _)| *name == k).map(|(_, v)| v.clone());
    LinuxClips::new(LinuxClipRuntime::new(&home, Audio::system(ctx.runner.clone()), env, Arc::new(recognition)))
}
