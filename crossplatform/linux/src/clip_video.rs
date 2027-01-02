//! Videoaufnahme unter Linux. Der Bildschirm läuft über `wf-recorder` oder `ffmpeg` nach `.partial/screen.mkv`, das Mikrofon
//! über dieselben Programme wie bei Meetings live nach `.partial/audio.wav`. Erst der Stopp fügt beide zu `video.mp4`
//! (H.264, AAC, faststart) zusammen.
//!
//! Zusagen:
//! - **Die Stimme geht nie verloren.** Sie liegt ab dem ersten Block auf der Platte, und `.partial/` verschwindet erst, wenn der
//!   fertige Clip steht. Scheitert etwas vorher, bleibt alles liegen; [`recover`] macht beim nächsten Start ein Video daraus.
//!   Darum heißt das Rohbild nicht `video.mp4`: `ClipStore::recover_partials` hielte es für fertig und löschte den Ton.
//! - **Kein Mikrofon und kein Rekorder bleibt zurück.** Ein Thread besitzt beide Programme; endet er, enden sie. Stirbt Tell,
//!   weckt der Kernel ihre Wächter: das Mikrofon ist sofort zu, der Rekorder schließt seine Datei und endet spätestens nach 10 s.
//! - **Fehlt das Mikrofon oder das Sprachmodell, entsteht das Video trotzdem** und die Oberfläche sagt, was fehlt.

use crate::{
    clips::{last_line, lock_path, LinuxClipRuntime, Rect},
    linux_capture::{ask_guard_to_end, die_with_parent, guarded_by, kill_group, mic_plan, place, Audio, Event, Track, STALLED},
    meetings::{lock_file, Engine, LockGuard},
};
use serde_json::Value;
use std::{
    fs::{self, File},
    io::{self, Write},
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex, MutexGuard, PoisonError,
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use tell_core::{
    asr::transcribe_long,
    platform::{CommandRunner, RunOptions},
    wav,
};
use tell_desktop::{
    clip_share::validate_mp4_file,
    clips::{Clip, ClipStore, PartialVideo, StudioStyle, VideoFinish},
    extensions::{ActiveVideoClip, VideoRecordRequest, VideoRecordStatus},
    meetings::{Speaker, SAMPLE_RATE},
};

const TICK: Duration = Duration::from_millis(20);
/// So oft stehen Ton und Dateikopf sicher auf der Platte
const SYNC: Duration = Duration::from_secs(1);
const MIC_RETRY: Duration = Duration::from_secs(2);
/// Lebt der Rekorder so lange, gilt der Start als geglückt, auch wenn er noch nichts geschrieben hat
const STARTED: Duration = Duration::from_millis(1500);
/// Länger als die Frist im Wächter ([`SOFT`])
const CLOSING: Duration = Duration::from_secs(12);
/// Zusammenfügen und Schneiden kopieren das Bild nur, aber auf einer langsamen Platte kann das dauern
const MUXING: Duration = Duration::from_secs(1800);
/// Mehr Vorsprung hat der Ton beim Start nie. Eine größere Abweichung ist ein Messfehler, dann wird nichts weggeschnitten.
const MAX_LEAD: f64 = 3.;

/// Wächter des Rekorders. `SIGTERM` (vom Stopp oder vom Kernel nach dem Tod von Tell) geht an die ganze Gruppe weiter, damit der
/// Rekorder seine Datei schließt; nach 10 s ist Schluss. Endet der Rekorder, endet die Gruppe.
const SOFT: &str = r#"trap 'trap "" TERM; kill -TERM -$$; (sleep 10; kill -9 -$$) &' TERM
"$@" & pid=$!
while kill -0 "$pid" 2>/dev/null; do wait "$pid"; done
kill -9 -$$"#;

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

// MARK: Befehle

fn strings<const N: usize>(args: [&str; N]) -> Vec<String> {
    args.map(str::to_string).to_vec()
}

/// Eingang `x11grab`; ein Bereich wird auf den Bildschirm begrenzt, sonst lehnt `ffmpeg` ihn ab
pub(crate) fn x11_input(display: &str, rect: Option<Rect>, screen: Option<(i32, i32)>) -> Vec<String> {
    let mut args = strings(["-f", "x11grab", "-framerate", "30"]);
    let Some((x, y, w, h)) = rect else {
        args.extend(["-i".into(), display.into()]);
        return args;
    };
    let (sw, sh) = screen.unwrap_or((i32::MAX, i32::MAX));
    let (left, top) = (x.clamp(0, sw - 2), y.clamp(0, sh - 2));
    let (right, bottom) = (x.saturating_add(w).min(sw), y.saturating_add(h).min(sh));
    args.extend(["-video_size".into(), format!("{}x{}", (right - left).max(2), (bottom - top).max(2))]);
    args.extend(["-i".into(), format!("{display}+{left},{top}")]);
    args
}

pub(crate) fn x11_args(display: &str, rect: Option<Rect>, screen: Option<(i32, i32)>, to: &Path) -> Vec<String> {
    let mut args = strings(["-hide_banner", "-loglevel", "error", "-nostdin", "-y"]);
    args.extend(x11_input(display, rect, screen));
    // H.264 braucht gerade Seiten; größer als 1920×1200 wird verkleinert, damit das Kodieren mitkommt
    args.extend(strings(["-vf", "scale=w='min(1920,iw)':h='min(1200,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2"]));
    args.extend(strings(["-c:v", "libx264", "-preset", "veryfast", "-crf", "23", "-pix_fmt", "yuv420p", "-g", "30"]));
    args.extend(strings(["-f", "matroska", "-cluster_time_limit", "1000", "-flush_packets", "1"]));
    args.push(to.to_string_lossy().into_owned());
    args
}

pub(crate) fn wayland_args(output: Option<&str>, rect: Option<Rect>, to: &Path) -> Vec<String> {
    // `-D`: auch ohne Bewegung Bilder liefern, sonst wird die Aufnahme kürzer als der Ton
    let mut args = strings(["-D", "-r", "30", "-c", "libx264", "-p", "preset=veryfast", "-p", "crf=23", "-p", "g=30"]);
    args.extend(strings(["-F", "scale=trunc(iw/2)*2:trunc(ih/2)*2", "-x", "yuv420p", "-m", "matroska"]));
    match (rect, output) {
        (Some((x, y, w, h)), _) => args.extend(["-g".into(), format!("{x},{y} {w}x{h}")]),
        (None, Some(output)) => args.extend(["-o".into(), output.into()]),
        _ => {}
    }
    args.extend(["-f".into(), to.to_string_lossy().into_owned()]);
    args
}

// MARK: Fertigstellen

fn ffmpeg(runner: &dyn CommandRunner, args: &[String]) -> Result<Vec<u8>, String> {
    let mut all = vec!["-hide_banner", "-loglevel", "error", "-nostdin", "-y"];
    all.extend(args.iter().map(String::as_str));
    let options = RunOptions { timeout: MUXING, max_output: Some(64 << 20), ..RunOptions::default() };
    let out = runner.run("ffmpeg", &all, &options).map_err(|e| format!("ffmpeg lief nicht: {e}."))?;
    if !out.success() {
        return Err(format!("ffmpeg scheiterte: {}.", last_line(&out.stderr)));
    }
    Ok(out.stdout)
}

fn text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct Probe {
    duration: f64,
    /// Der Rekorder hat die Datei selbst geschlossen, nur dann steht die Länge im Kopf
    closed: bool,
    width: u32,
    height: u32,
    audio: bool,
}

fn probe(runner: &dyn CommandRunner, path: &Path) -> Option<Probe> {
    let path = text(path);
    let ask = |args: &[&str]| {
        let args = [&["-v", "error"], args, &[path.as_str()]].concat();
        runner.run("ffprobe", &args, &RunOptions { timeout: MUXING, ..RunOptions::default() }).ok().filter(|o| o.success()).map(|o| o.stdout_str())
    };
    let v: Value = serde_json::from_str(&ask(&["-show_entries", "format=start_time,duration:stream=codec_type,width,height", "-of", "json"])?).ok()?;
    let streams = v["streams"].as_array()?;
    let video = streams.iter().find(|s| s["codec_type"] == "video")?;
    let side = |k: &str| video[k].as_u64().and_then(|n| u32::try_from(n).ok()).unwrap_or(0);
    let seconds = |k: &str| v["format"][k].as_str().and_then(|d| d.parse::<f64>().ok());
    // `wf-recorder` zählt ab seinem Start, nicht ab dem ersten Bild: Die Länge im Kopf enthält dann auch die Zeit davor
    let first = seconds("start_time").filter(|s| s.is_finite() && *s > 0.).unwrap_or(0.);
    let header = seconds("duration");
    let duration = header.or_else(|| {
        // Hart beendet: Die Länge steht dann nicht im Kopf, aber am letzten Bild
        let times = ask(&["-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0"])?;
        times.lines().filter_map(|l| l.trim().trim_end_matches(',').parse::<f64>().ok()).reduce(f64::max).map(|t| t + 1. / 30.)
    });
    let duration = duration.map(|d| d - first);
    Some(Probe { duration: duration.filter(|d| d.is_finite() && *d > 0.)?, closed: header.is_some(), width: side("width"), height: side("height"), audio: streams.iter().any(|s| s["codec_type"] == "audio") })
}

fn screen_path(partial: &PartialVideo) -> PathBuf {
    partial.dir.join("screen.mkv")
}

/// Bild und Ton zu `mux.mp4`. `end` ist die Sekunde des letzten Bildes auf der Zeitachse des Tons: Der Anfang des Bildes liegt
/// um den Unterschied zur Bildlänge später. Das gilt nur, wenn das Bild bis dahin reicht. Nach einem Absturz oder einem hart
/// beendeten Rekorder fehlt sein Ende, dann beginnen beide bei null und der Ton bleibt ganz.
fn mux(runner: &dyn CommandRunner, partial: &PartialVideo, end: Option<f64>) -> Result<(PathBuf, Probe), String> {
    let screen = screen_path(partial);
    let seen = probe(runner, &screen).ok_or("Es kam kein Bild an.")?;
    let voice = partial.audio_path();
    // Kopf nach einem Absturz reparieren, sonst fehlte der letzte Ton
    if let Ok(mut f) = File::options().read(true).write(true).open(&voice) {
        wav::repair(&mut f, SAMPLE_RATE).map_err(|e| format!("Ton nicht lesbar: {e}."))?;
    }
    let seconds = fs::metadata(&voice).map_or(0., |m| m.len().saturating_sub(wav::HEADER_LEN) as f64 / (SAMPLE_RATE as f64 * 2.));
    let mut args = vec!["-i".into(), text(&screen)];
    if seconds > 0. {
        let lead = end.filter(|_| seen.closed).map_or(0., |end| end - seen.duration);
        if lead > 0.02 && lead < MAX_LEAD.min(seconds) {
            args.extend(["-ss".into(), format!("{lead:.3}")]);
        } else if lead < -0.02 {
            args.extend(["-itsoffset".into(), format!("{:.3}", -lead)]);
        }
        args.extend(["-i".into(), text(&voice)]);
        args.extend(strings(["-map", "0:v:0", "-map", "1:a:0", "-c:a", "aac", "-b:a", "128k"]));
    } else {
        args.extend(strings(["-map", "0:v:0"]));
    }
    let to = partial.dir.join("mux.mp4");
    args.extend(strings(["-c:v", "copy", "-movflags", "+faststart", "-f", "mp4"]));
    args.push(text(&to));
    ffmpeg(runner, &args)?;
    validate_mp4_file(&to).map_err(|e| format!("Das Video ist unvollständig: {e}."))?;
    let made = probe(runner, &to).ok_or("Das Video ist nicht lesbar.")?;
    if seconds > 0. && !made.audio {
        return Err("Im Video fehlt der Ton.".into());
    }
    Ok((to, made))
}

fn thumb(runner: &dyn CommandRunner, video: &Path, duration: f64) -> Option<Vec<u8>> {
    let at = format!("{:.3}", (duration / 2.).min(1.));
    let mut args = vec!["-ss".into(), at, "-i".into(), text(video)];
    args.extend(strings(["-frames:v", "1", "-vf", "scale=640:-2", "-c:v", "png", "-f", "image2pipe", "-"]));
    ffmpeg(runner, &args).ok().filter(|png| png.starts_with(b"\x89PNG\r\n\x1a\n"))
}

/// Alles zusammenfügen und den Clip sichern. `transcribe` läuft erst, wenn das Video steht.
fn complete(runner: &dyn CommandRunner, store: &ClipStore, partial: &PartialVideo, end: Option<f64>, transcribe: impl FnOnce() -> String) -> Result<Clip, String> {
    let (made, p) = mux(runner, partial, end)?;
    let finish = VideoFinish { duration_sec: p.duration, width: p.width, height: p.height, thumb_png: thumb(runner, &made, p.duration), transcript: transcribe() };
    fs::rename(&made, partial.video_path()).map_err(|e| format!("Video nicht gesichert: {e}."))?;
    store.finalize_video(partial, finish).map_err(|e| format!("Video nicht gesichert: {e}."))
}

/// Aufnahmen retten, die ein Absturz offen ließ. Was sich nicht retten lässt, bleibt liegen, und die Oberfläche bietet es an.
/// Nur aufrufen, solange niemand aufnimmt.
pub(crate) fn recover(store: &ClipStore, runner: &dyn CommandRunner) {
    for (mut clip, _) in store.list_partials().unwrap_or_default() {
        clip.studio_style = StudioStyle::Original;
        let Some(dir) = store.partial_audio_path(&clip.id).ok().and_then(|p| Some(p.parent()?.to_path_buf())) else { continue };
        let partial = PartialVideo { clip, dir };
        if fs::metadata(screen_path(&partial)).is_ok_and(|m| m.len() > 0) {
            if let Err(e) = complete(runner, store, &partial, None, String::new) {
                eprintln!("tell: unterbrochene Videoaufnahme nicht gerettet: {e}");
            }
        }
    }
}

/// Abschnitt ohne Neukodierung nach `dst`. Der Anfang liegt auf dem letzten Schlüsselbild davor (höchstens 1 s früher).
pub(crate) fn cut(runner: &dyn CommandRunner, src: &Path, dst: &Path, from: f64, to: f64) -> Result<(), String> {
    if !runner.exists("ffmpeg") {
        return Err("Zum Zuschneiden fehlt `ffmpeg` (Paket ffmpeg).".into());
    }
    let mut args = vec!["-ss".into(), format!("{from:.3}"), "-to".into(), format!("{to:.3}"), "-i".into(), text(src)];
    args.extend(strings(["-c", "copy", "-movflags", "+faststart", "-f", "mp4"]));
    args.push(text(dst));
    ffmpeg(runner, &args)?;
    validate_mp4_file(dst).map(|_| ()).map_err(|e| e.to_string())
}

// MARK: Aufnahme-Thread

/// Bildschirm-Rekorder mit Wächter
struct Screen {
    child: Child,
    ended: bool,
}

impl Screen {
    fn open(command: Command, log: &Path) -> io::Result<Self> {
        let mut process = guarded_by(SOFT, command);
        process.stdin(Stdio::null()).stdout(Stdio::null()).stderr(File::create(log)?).process_group(0);
        die_with_parent(&mut process);
        Ok(Self { child: process.spawn()?, ended: false })
    }
    fn running(&mut self) -> bool {
        if !self.ended && !matches!(self.child.try_wait(), Ok(None)) {
            self.ended = true;
        }
        !self.ended
    }
    /// Datei schließen lassen, notfalls hart beenden. Danach ist der Prozess abgeholt.
    fn end(&mut self) {
        if !self.running() {
            return;
        }
        // Der Wächter gibt es weiter. Ein zweites Signal an die Gruppe ließe `ffmpeg` abbrechen, ohne die Datei zu schließen.
        ask_guard_to_end(self.child.id());
        let deadline = Instant::now() + CLOSING;
        while self.running() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        if self.running() {
            kill_group(self.child.id());
            let _ = self.child.wait();
            self.ended = true;
        }
    }
}

impl Drop for Screen {
    fn drop(&mut self) {
        self.end();
    }
}

/// Wachsende WAV-Datei
struct Voice {
    file: File,
    samples: u64,
    synced: Instant,
}

impl Voice {
    fn create(path: &Path) -> io::Result<Self> {
        let mut file = File::create(path)?;
        file.write_all(&wav::header(0, SAMPLE_RATE, 1))?;
        Ok(Self { file, samples: 0, synced: Instant::now() })
    }
    fn write(&mut self, start: u64, pcm: &[i16]) -> io::Result<()> {
        let gap = vec![0u8; (start.saturating_sub(self.samples) * 2) as usize];
        let bytes: Vec<u8> = gap.into_iter().chain(pcm.iter().flat_map(|s| s.to_le_bytes())).collect();
        // An die feste Stelle: ein halb gelungener Schreibversuch verschiebt den Rest nicht
        wav::write_all_at(&self.file, &bytes, wav::HEADER_LEN + self.samples * 2)?;
        self.samples += bytes.len() as u64 / 2;
        Ok(())
    }
    fn sync(&mut self) -> io::Result<()> {
        self.synced = Instant::now();
        wav::patch_sizes(&mut self.file, self.samples * 2)?;
        self.file.sync_data()
    }
}

/// Mikrofon der Aufnahme. Fällt es aus, sucht es alle 2 s neu.
struct Mic {
    audio: Audio,
    home: PathBuf,
    voice: Voice,
    track: Option<Track>,
    opened: u64,
    tried: Instant,
    notice: Option<String>,
    level: f32,
}

impl Mic {
    fn open(&mut self, inbox: &mpsc::Sender<Event>) {
        self.tried = Instant::now();
        self.opened += 1;
        match mic_plan(&self.audio.runner, &self.home) {
            Ok(command) => match Track::open(&self.audio, Speaker::Du, self.opened, &command, inbox) {
                Ok(track) => self.track = Some(track),
                Err(_) => self.notice = Some("Mikrofon geht nicht auf. Tell versucht es weiter.".into()),
            },
            Err(why) => self.notice = Some(why.notice),
        }
    }
    fn lost(&mut self, why: &str) {
        self.track = None;
        self.level = 0.;
        self.notice = Some(format!("Mikrofon {why} Tell verbindet neu, sobald es wieder da ist."));
    }
    fn hear(&mut self, event: Event, origin: Instant) {
        let current = |id: u64, me: &Self| me.track.as_ref().is_some_and(|t| t.id == id);
        match event {
            Event::Pcm { track, at, pcm, .. } if current(track, self) => {
                let Some(open) = self.track.as_mut() else { return };
                let arrived = (at.saturating_duration_since(origin).as_secs_f64() * SAMPLE_RATE as f64) as u64;
                let start = place(self.voice.samples, arrived, pcm.len() as u64, !open.heard);
                (open.alive, open.heard) = (at, true);
                let power = pcm.iter().map(|s| (*s as f64 / 32768.).powi(2)).sum::<f64>() / pcm.len() as f64;
                self.level = (power.sqrt() * 6.).min(1.) as f32;
                self.notice = self.voice.write(start, &pcm).err().map(|e| format!("Ton lässt sich gerade nicht speichern ({e})."));
            }
            Event::Ended { track, .. } if current(track, self) => self.lost("wurde getrennt."),
            _ => {}
        }
    }
    fn turn(&mut self, inbox: &mpsc::Sender<Event>) {
        if self.track.as_ref().is_some_and(|t| t.alive.elapsed() > STALLED) {
            self.lost("liefert nichts.");
        }
        if self.track.is_none() && self.tried.elapsed() > MIC_RETRY {
            self.open(inbox);
        }
        if self.voice.synced.elapsed() > SYNC {
            if let Err(e) = self.voice.sync() {
                self.notice = Some(format!("Ton lässt sich gerade nicht speichern ({e})."));
            }
        }
    }
}

/// Was der Aufnahme-Thread hinterlässt
#[derive(Default)]
struct Done {
    /// Sekunde des letzten Bildes seit Beginn des Tons
    end: f64,
    heard: bool,
    warning: Option<String>,
}

struct Job {
    screen: Command,
    partial: PartialVideo,
    mic: Option<(Audio, PathBuf)>,
    hint: Option<String>,
    status: Arc<Mutex<VideoRecordStatus>>,
    stop: Arc<AtomicBool>,
}

fn record(job: Job, ready: &mpsc::SyncSender<Result<(), String>>) -> Result<Done, String> {
    let Job { screen, partial, mic, hint, status, stop } = job;
    let log = partial.dir.join("recorder.log");
    let (inbox, events) = mpsc::channel();
    let io = |e: io::Error| format!("Aufnahmeordner nicht beschreibbar: {e}");
    let origin = Instant::now();
    let mut mic = match mic {
        Some((audio, home)) => {
            let voice = Voice::create(&partial.audio_path()).map_err(io)?;
            let mut mic = Mic { audio, home, voice, track: None, opened: 0, tried: origin, notice: None, level: 0. };
            mic.open(&inbox);
            Some(mic)
        }
        None => None,
    };
    let mut screen = Screen::open(screen, &log).map_err(|e| format!("Der Bildschirm-Rekorder startet nicht: {e}"))?;
    let begun = Instant::now();
    let mut started = false;
    let mut end = None;
    loop {
        if let Ok(event) = events.recv_timeout(TICK) {
            for event in std::iter::once(event).chain(events.try_iter()) {
                if let Some(mic) = &mut mic {
                    mic.hear(event, origin);
                }
            }
        }
        if let Some(mic) = &mut mic {
            mic.turn(&inbox);
        }
        let running = screen.running();
        if !started {
            let wrote = fs::metadata(screen_path(&partial)).is_ok_and(|m| m.len() > 0);
            if !running && !wrote {
                return Err(format!("Der Bildschirm lässt sich nicht aufnehmen: {}.", last_line(&fs::read(&log).unwrap_or_default())));
            }
            if wrote || begun.elapsed() > STARTED {
                started = true;
                let _ = ready.send(Ok(()));
            }
        }
        if !running && end.is_none() {
            end = Some(origin.elapsed().as_secs_f64());
        }
        let broken = end.map(|_| match &mic {
            Some(_) => "Das Bild ist abgebrochen. Der Ton läuft weiter; stoppen sichert beides.".to_string(),
            None => "Das Bild ist abgebrochen. Stoppen sichert, was da ist.".into(),
        });
        let notices = [broken, mic.as_ref().and_then(|m| m.notice.clone()), hint.clone()];
        *lock(&status) = VideoRecordStatus {
            elapsed_sec: origin.elapsed().as_secs_f64(),
            mic_level: mic.as_ref().map_or(0., |m| m.level),
            mic: mic.as_ref().is_some_and(|m| m.track.is_some()),
            camera: false,
            frames: 0, // zählt unter Linux niemand mit
            warning: notices.into_iter().flatten().reduce(|a, b| format!("{a} {b}")),
        };
        if stop.load(Ordering::Acquire) {
            break;
        }
    }
    // Mikrofon zuerst zu, dann den Rest sichern, der schon gelesen war, und das Bild abschließen
    let mut heard = false;
    if let Some(mic) = &mut mic {
        if let Some(track) = &mut mic.track {
            track.end();
        }
        let rest: Vec<Event> = events.try_iter().filter(|e| matches!(e, Event::Pcm { .. })).collect();
        rest.into_iter().for_each(|e| mic.hear(e, origin));
        mic.voice.sync().map_err(|e| format!("Ton nicht gesichert: {e}."))?;
        heard = mic.voice.samples > 0;
    }
    let end = end.unwrap_or_else(|| origin.elapsed().as_secs_f64());
    screen.end();
    let warning = lock(&status).warning.clone();
    Ok(Done { end, heard, warning })
}

// MARK: Laufende Aufnahme

pub struct LinuxVideoClip {
    runtime: LinuxClipRuntime,
    store: ClipStore,
    partial: PartialVideo,
    engine: Option<Arc<Engine>>,
    /// Ton gewünscht
    wants_mic: bool,
    status: Arc<Mutex<VideoRecordStatus>>,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<Result<Done, String>>>,
    /// Zuletzt: Erst endet die Aufnahme, dann darf ein anderes Tell
    _lock: LockGuard,
}

impl LinuxVideoClip {
    pub fn start(runtime: &LinuxClipRuntime, store: ClipStore, mut partial: PartialVideo, request: &VideoRecordRequest) -> Result<Self, String> {
        let mut held = lock_file(&lock_path(&runtime.home))
            .map_err(|e| format!("Datenordner nicht beschreibbar: {e}"))?
            .ok_or("In einem anderen Tell-Fenster läuft schon eine Videoaufnahme.")?;
        held.name(&partial.clip.id).map_err(|e| format!("Aufnahme-Sperre nicht schreibbar: {e}"))?;
        let (program, args, title) = runtime.screen_command(request, &screen_path(&partial))?;
        partial.clip.window_title = title;
        // Den Obsidian-Look rendert nur Windows
        partial.clip.studio_style = StudioStyle::Original;
        let (status, stop) = (Arc::new(Mutex::default()), Arc::new(AtomicBool::new(false)));
        let job = Job {
            screen: (runtime.launch)(program, &args),
            partial: partial.clone(),
            mic: request.mic.then(|| (runtime.audio.clone(), runtime.home.clone())),
            hint: request.camera.then(|| "Die Kamera im Bild gibt es unter Linux noch nicht.".into()),
            status: Arc::clone(&status),
            stop: stop.clone(),
        };
        let (ready, opened) = mpsc::sync_channel(2);
        let run = move || {
            let done = record(job, &ready);
            if let Err(e) = &done {
                let _ = ready.try_send(Err(e.clone())); // nur vor dem geglückten Start hört noch jemand zu
            }
            done
        };
        let thread = thread::Builder::new().name("tell-video-capture".into()).spawn(run).map_err(|e| e.to_string())?;
        if let Err(e) = opened.recv().unwrap_or_else(|_| Err("Die Aufnahme ist beim Start abgestürzt.".into())) {
            let _ = thread.join();
            return Err(e);
        }
        let engine = (request.mic && runtime.recognition.missing().is_none()).then(|| Engine::prepare(runtime.recognition.clone()));
        *lock(&runtime.recording) = Some(partial.clip.id.clone());
        Ok(Self { runtime: runtime.clone(), store, partial, engine, wants_mic: request.mic, status, stop, thread: Some(thread), _lock: held })
    }

    fn join(&mut self) -> Result<Done, String> {
        self.stop.store(true, Ordering::Release);
        let thread = self.thread.take().ok_or("Die Aufnahme ist schon beendet.")?;
        thread.join().map_err(|_| "Die Aufnahme ist abgestürzt.".to_string())?
    }

    fn transcribe(&self) -> Result<String, String> {
        let engine = match &self.engine {
            Some(engine) => engine.wait().ok_or("die Spracherkennung lädt nicht")?,
            None => return Err(self.runtime.recognition.missing().unwrap_or_else(|| "die Spracherkennung lädt nicht".into())),
        };
        let pcm = wav::read_pcm16(&self.partial.audio_path()).map_err(|e| e.to_string())?;
        transcribe_long(&*engine, &wav::to_f32(&pcm.samples), pcm.sample_rate).map_err(|e| e.to_string())
    }
}

impl ActiveVideoClip for LinuxVideoClip {
    fn id(&self) -> &str {
        &self.partial.clip.id
    }
    fn status(&self) -> VideoRecordStatus {
        lock(&self.status).clone()
    }
    fn stop(mut self: Box<Self>) -> Result<(Clip, Option<String>), String> {
        let done = self.join()?;
        let mut notes = vec![];
        if self.wants_mic && !done.heard {
            notes.push("Ohne Mikrofon aufgenommen.".to_string());
        }
        notes.extend(done.warning);
        let transcribe = || {
            if !done.heard {
                return String::new();
            }
            self.transcribe().unwrap_or_else(|e| {
                notes.push(format!("Transkript fehlt ({}); das Video ist vollständig.", e.trim_end_matches('.')));
                String::new()
            })
        };
        let clip = complete(self.runtime.runner(), &self.store, &self.partial, Some(done.end), transcribe)?;
        Ok((clip, (!notes.is_empty()).then(|| notes.join(" "))))
    }
    fn cancel(mut self: Box<Self>) {
        let _ = self.join();
        let _ = self.store.discard_partial(&self.partial);
    }
}

/// Ohne `stop` und `cancel` bleibt `.partial/` für [`recover`] liegen
impl Drop for LinuxVideoClip {
    fn drop(&mut self) {
        let _ = self.join();
        let mut recording = lock(&self.runtime.recording);
        if recording.as_deref() == Some(self.partial.clip.id.as_str()) {
            *recording = None;
        }
    }
}
